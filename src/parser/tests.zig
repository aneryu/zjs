//! Exercises lexer/parser semantics and emitted bytecode invariants.
const runtime_owner = @import("../runtime.zig");
const std = @import("std");
const ByteList = @import("../core/byte_list.zig").ByteList;
const zjs = @import("zjs");
const engine = zjs;
const core = zjs.core;
const parser = zjs.parser;
const function_def = zjs.bytecode.function_def;
const qop = zjs.bytecode.opcode.op;
const op = zjs.bytecode.opcode.op;

const t = zjs.parser.token;
const QjsLexer = zjs.parser.Lexer;
const parser_core = zjs.parser.Parser;
const Emitter = parser_core.Emitter;
const atom = zjs.core.atom;
const function_def_mod = zjs.bytecode.function_def;
const ParseState = engine.parser.Parser.ParseState;
const test_entry = zjs.compiler.test_entry;

fn reclaimNow(rt: *core.JSRuntime) void {
    _ = rt.collectForTest() catch |err| std.debug.panic("collectForTest: {s}", .{@errorName(err)});
}

test "parser control targets allocate only their two stacks and an empty body needs neither" {
    var env = try LexerTestEnv.init();
    defer env.deinit();
    const rt = env.rt;
    const native = rt.nativeAllocator();
    var scratch = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var lex = env.lexer("");
    defer lex.deinit();
    var state: ParseState = undefined;
    try state.initWithFunctionDefAllocatorInto(&lex, rt, native, native, native, native, scratch.allocator(), rt.atoms, atom.null_atom);
    state.runtime = rt;
    defer state.deinit(rt);

    scratch.fail_index = scratch.alloc_index;
    try parser_core.parseProgramStatements(&state, .{ .func = true, .func_with_label = true, .other = true });
    try state.ensureBuilderForFd(state.curFunc());
    scratch.fail_index = scratch.alloc_index + 2;
    const control = @import("emitter.zig");
    try control.pushBreakFrame(&state);
    try control.patchContinueFrame(&state);
    try control.popBreakFrameAndPatch(&state);
}

test "dynamic function parameter delimiters must belong to the same parsed list" {
    const rt = try core.runtime.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const realm = try core.context.RealmContext.create(rt, .{});
    defer realm.destroy();

    const prefix = "(function anonymous(";
    const params = "a = function nested(x) { return x; }, /* ) */ ...rest";
    const source = prefix ++ params ++ "\n) { return a; })";
    var boundary: parser.ParameterListBoundary = .{
        .open = prefix.len - 1,
        .close = prefix.len + params.len + 1,
    };
    const options: parser.Options = .{ .mode = .eval_direct, .parameter_list_boundary = &boundary };
    var parsed = try parser.compile(.{ .realm = realm }, source, options);
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expect(boundary.matched);

    boundary.close = prefix.len + "a = function nested(x".len;
    var again = try parser.compile(.{ .realm = realm }, source, options);
    defer again.deinit();
    try std.testing.expect(again.syntax_error == null);
    try std.testing.expect(!boundary.matched);
}

test "scope proof cache bounds ancestor scans across sibling functions" {
    const ScopeProofTestCounters = function_def.ScopeProofTestCounters;
    const rt = try core.runtime.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const realm = try core.context.RealmContext.create(rt, .{});
    defer realm.destroy();

    const sibling_count = 32;
    var source: ByteList = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "function outer(x) { return [");
    for (0..sibling_count) |_| {
        try source.appendSlice(std.testing.allocator, "function() { return x; },");
    }
    try source.appendSlice(std.testing.allocator, "]; }");

    const before = ScopeProofTestCounters.validations;
    const hits_before = ScopeProofTestCounters.cache_hits;
    var parsed = try parser.compile(.{ .realm = realm }, source.items, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
    // Each function needs its own entry proof and, at most, one proof as
    // an ancestor. Siblings must actually reuse that ancestor proof.
    const function_count = sibling_count + 2;
    errdefer std.debug.print("scope proofs: {d} validations for {d} functions, {d} cache hits\n", .{
        ScopeProofTestCounters.validations - before,
        function_count,
        ScopeProofTestCounters.cache_hits - hits_before,
    });
    try std.testing.expect(ScopeProofTestCounters.validations - before <= 2 * function_count);
    try std.testing.expect(ScopeProofTestCounters.cache_hits - hits_before >= sibling_count - 1);
}

// ================== LEXER TESTS ==================

const LexerTestEnv = struct {
    rt: *engine.core.runtime.JSRuntime,
    fn init() !LexerTestEnv {
        return .{ .rt = try engine.core.runtime.JSRuntime.create(std.testing.allocator, .{}) };
    }
    fn deinit(self: *LexerTestEnv) void {
        self.rt.destroy();
    }
    fn lexer(self: *LexerTestEnv, src: []const u8) QjsLexer {
        return QjsLexer.init(std.testing.allocator, self.rt.atoms, src);
    }
};

test "in-place parser root releases partial initialization and can retry" {
    var env = try LexerTestEnv.init();
    defer env.deinit();
    const rt = env.rt;
    const name = try rt.internAtom("in-place-root.js");
    const native = rt.nativeAllocator();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var lex = env.lexer("42");
    defer lex.deinit();
    var state: ParseState = undefined;
    try std.testing.expectError(error.OutOfMemory, state.initWithFunctionDefAllocatorInto(&lex, rt, native, failing.allocator(), native, native, native, rt.atoms, name));
    var invalid = env.lexer("'unterminated");
    defer invalid.deinit();
    try std.testing.expectError(error.UnterminatedString, state.initWithFunctionDefAllocatorInto(&invalid, rt, native, std.testing.allocator, native, native, native, rt.atoms, name));
    try state.initWithFunctionDefAllocatorInto(&lex, rt, native, std.testing.allocator, native, native, native, rt.atoms, name);
    state.runtime = rt;
    defer state.deinit(rt);
    try state.activateCompileRoots();
    try std.testing.expect(state.curFunc() == &state.function_def);
    try std.testing.expect(state.compile_value_roots_registered);
}

/// Free a token's owned payload. A thin wrapper so `defer` sites read
/// `freeToken(&lx, &tok)` in argument order rather than as a method call.
fn freeToken(lx: *QjsLexer, tok: *t.Token) void {
    lx.freeToken(tok);
}

// ---- F1.1 / F1.5 -----------------------------------------------------

test "F1.5: every keyword token maps to its predefined atom" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    const cases = .{
        .{ "null", .kw_null, "null" },
        .{ "false", .kw_false, "false" },
        .{ "true", .kw_true, "true" },
        .{ "if", .kw_if, "if" },
        .{ "else", .kw_else, "else" },
        .{ "return", .kw_return, "return" },
        .{ "var", .kw_var, "var" },
        .{ "this", .kw_this, "this" },
        .{ "delete", .kw_delete, "delete" },
        .{ "void", .kw_void, "void" },
        .{ "typeof", .kw_typeof, "typeof" },
        .{ "new", .kw_new, "new" },
        .{ "in", .kw_in, "in" },
        .{ "instanceof", .kw_instanceof, "instanceof" },
        .{ "do", .kw_do, "do" },
        .{ "while", .kw_while, "while" },
        .{ "for", .kw_for, "for" },
        .{ "break", .kw_break, "break" },
        .{ "continue", .kw_continue, "continue" },
        .{ "switch", .kw_switch, "switch" },
        .{ "case", .kw_case, "case" },
        .{ "default", .kw_default, "default" },
        .{ "throw", .kw_throw, "throw" },
        .{ "try", .kw_try, "try" },
        .{ "catch", .kw_catch, "catch" },
        .{ "finally", .kw_finally, "finally" },
        .{ "function", .kw_function, "function" },
        .{ "debugger", .kw_debugger, "debugger" },
        .{ "with", .kw_with, "with" },
        .{ "class", .kw_class, "class" },
        .{ "const", .kw_const, "const" },
        .{ "enum", .kw_enum, "enum" },
        .{ "export", .kw_export, "export" },
        .{ "extends", .kw_extends, "extends" },
        .{ "import", .kw_import, "import" },
        .{ "super", .kw_super, "super" },
        .{ "implements", .kw_implements, "implements" },
        .{ "interface", .kw_interface, "interface" },
        .{ "let", .kw_let, "let" },
        .{ "package", .kw_package, "package" },
        .{ "private", .kw_private, "private" },
        .{ "protected", .kw_protected, "protected" },
        .{ "public", .kw_public, "public" },
        .{ "static", .kw_static, "static" },
        .{ "yield", .kw_yield, "yield" },
        .{ "await", .kw_await, "await" },
    };

    inline for (cases) |c| {
        var lx = env.lexer(c[0]);
        var tok = try lx.next();
        defer freeToken(&lx, &tok);
        try std.testing.expectEqual(@as(t.Kind, c[1]), tok.kind);
        const ka = @as(t.Kind, c[1]).keywordAtom();
        try std.testing.expectEqual(tok.payload.ident.atom, ka);
        const expected_atom = try env.rt.atoms.internString(c[2]);
        try std.testing.expectEqual(expected_atom, ka);
    }
}

test "F1: of remains an identifier in ordinary lexing" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("of");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);

    try std.testing.expectEqual(t.Kind.ident, tok.kind);
    const name = env.rt.atoms.name(tok.payload.ident.atom).?;
    try std.testing.expectEqualStrings("of", name);
}

test "F1: freeToken releases its identifier atom owner" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("lexer_token_owned_probe_s5");
    var tok = try lx.next();
    try std.testing.expectEqual(t.Kind.ident, tok.kind);
    try std.testing.expect(env.rt.atoms.name(tok.payload.ident.atom) != null);

    lx.freeToken(&tok);
}

test "F1: replacing a token releases its owner and stays safe on lexer error" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("lexer_replace_owned_probe @");
    var tok = try lx.next();
    try std.testing.expect(env.rt.atoms.name(tok.payload.ident.atom) != null);

    try std.testing.expectError(error.InvalidIdentifier, lx.nextIntoReplacing(&tok));
    switch (tok.payload) {
        .none => {},
        else => return error.TestUnexpectedResult,
    }
    // The failed replacement invalidated the released payload, so ordinary
    // parser cleanup remains idempotent instead of releasing the atom twice.
    lx.freeToken(&tok);
}

test "F1: punctuators use raw ASCII for single-character tokens" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("(){};,:");
    inline for ("(){};,:") |ch| {
        var tok = try lx.next();
        defer freeToken(&lx, &tok);
        try std.testing.expectEqual(@as(t.Kind, @fromBackingInt(@intCast(ch))), tok.kind);
    }
    var eof = try lx.next();
    defer freeToken(&lx, &eof);
    try std.testing.expectEqual(t.Kind.eof, eof.kind);
}

test "F1: multi-character operator sequences land on TOK_* values" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    const Case = struct { src: []const u8, val: t.Kind };
    const cases = [_]Case{
        .{ .src = "===", .val = .strict_eq },
        .{ .src = "!==", .val = .strict_neq },
        .{ .src = "==", .val = .eq },
        .{ .src = "!=", .val = .neq },
        .{ .src = "<=", .val = .lte },
        .{ .src = ">=", .val = .gte },
        .{ .src = "<<", .val = .shl },
        .{ .src = ">>", .val = .sar },
        .{ .src = ">>>", .val = .shr },
        .{ .src = ">>>=", .val = .shr_assign },
        .{ .src = "**", .val = .pow },
        .{ .src = "**=", .val = .pow_assign },
        .{ .src = "&&", .val = .land },
        .{ .src = "||", .val = .lor },
        .{ .src = "??", .val = .double_question_mark },
        .{ .src = "??=", .val = .double_question_mark_assign },
        .{ .src = "?.", .val = .question_mark_dot },
        .{ .src = "...", .val = .ellipsis },
        .{ .src = "=>", .val = .arrow },
        .{ .src = "++", .val = .inc },
        .{ .src = "--", .val = .dec },
        .{ .src = "+=", .val = .plus_assign },
        .{ .src = "-=", .val = .minus_assign },
    };
    for (cases) |c| {
        var lx = env.lexer(c.src);
        var tok = try lx.next();
        defer freeToken(&lx, &tok);
        try std.testing.expectEqual(c.val, tok.kind);
    }
}

// ---- F1.2 ------------------------------------------------------------

test "F1.2: numeric literals (decimal, hex, octal, binary, exponent, separators)" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    const Case = struct { src: []const u8, expected: f64 };
    const cases = [_]Case{
        .{ .src = "0", .expected = 0 },
        .{ .src = "42", .expected = 42 },
        .{ .src = "1_000_000", .expected = 1_000_000 },
        .{ .src = "0xFF", .expected = 255 },
        .{ .src = "0b1010", .expected = 10 },
        .{ .src = "0o17", .expected = 15 },
        .{ .src = "1.5", .expected = 1.5 },
        .{ .src = "1e3", .expected = 1000 },
        .{ .src = "1.25e2", .expected = 125 },
        .{ .src = ".5", .expected = 0.5 },
    };
    for (cases) |c| {
        var lx = env.lexer(c.src);
        var tok = try lx.next();
        defer freeToken(&lx, &tok);
        try std.testing.expectEqual(t.Kind.number, tok.kind);
        try std.testing.expect(!tok.payload.num.is_bigint);
        try std.testing.expectApproxEqAbs(c.expected, tok.payload.num.value, 1e-9);
    }
}

test "direct eval this is a scope_get_var against the caller seed" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const this_atom = try rt.internAtom("this");
    const seeds = [_]parser.EvalClosureSeed{.{
        .var_name = this_atom,
        .closure_type = .local,
        .var_idx = 0,
        .is_lexical = false,
        .is_const = false,
        .var_kind = .normal,
    }};
    var parsed = try compileForTest(
        rt,
        "this",
        .{ .mode = .eval_direct, .filename = "<eval>", .eval_closure_seed = &seeds },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(@as(usize, 0), countOpcode(parsed.byteCode(), op.push_this));
    try std.testing.expect(countOpcode(parsed.byteCode(), op.get_var_ref) +
        countOpcode(parsed.byteCode(), op.get_var_ref0) > 0);
}

test "F1.2: numeric literals have no 128-byte length cap" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    const ones_128 = &@as([128]u8, @splat('1'));
    const ones_129 = &@as([129]u8, @splat('1'));
    const one_e200 = "1" ++ &@as([200]u8, @splat('0'));
    const tiny = "0." ++ &@as([140]u8, @splat('0')) ++ "1";
    const nines_400 = &@as([400]u8, @splat('9'));
    const hex_130 = "0x" ++ &@as([130]u8, @splat('1'));

    const Case = struct { src: []const u8, expected: f64 };
    const cases = [_]Case{
        .{ .src = ones_128, .expected = 1.1111111111111112e+127 },
        .{ .src = ones_129, .expected = 1.1111111111111112e+128 },
        .{ .src = one_e200, .expected = 1e+200 },
        .{ .src = tiny, .expected = 1e-141 },
        .{ .src = nines_400, .expected = std.math.inf(f64) },
        .{ .src = hex_130, .expected = 2.288265886710203e+155 },
    };
    for (cases) |c| {
        var lx = env.lexer(c.src);
        var tok = try lx.next();
        defer freeToken(&lx, &tok);
        try std.testing.expectEqual(t.Kind.number, tok.kind);
        try std.testing.expect(!tok.payload.num.is_bigint);
        if (std.math.isInf(c.expected)) {
            try std.testing.expect(std.math.isPositiveInf(tok.payload.num.value));
        } else {
            try std.testing.expectEqual(c.expected, tok.payload.num.value);
        }
    }
}

test "F1.2: bigint suffix records is_bigint and source text" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("9007199254740993n");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.Kind.number, tok.kind);
    try std.testing.expect(tok.payload.num.is_bigint);
    try std.testing.expectEqualStrings("9007199254740993", tok.payload.num.bigint_text);
}

test "F1.2: string escapes (basic, hex, unicode short and braced, surrogate pair)" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("\"a\\nb\\tc\\x41\\u0041\\u{1F600}\"");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.Kind.string, tok.kind);
    // a\nb\tcAA<U+1F600>  — last cp encodes to F0 9F 98 80
    const want = "a\nb\tcAA\xF0\x9F\x98\x80";
    try std.testing.expectEqualStrings(want, tok.payload.str.bytes);
    try std.testing.expectEqual(@as(u8, '"'), tok.payload.str.sep);
}

test "escaped string lexer hands off its decode buffer when the allocator can shrink it" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    const prefix = &@as([320]u8, @splat('a'));
    var storage: [std.ArrayList(u8).growCapacity(prefix.len)]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var lx = QjsLexer.init(fixed.allocator(), env.rt.atoms, "'" ++ prefix ++ "\\n'");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.Kind.string, tok.kind);
    try std.testing.expectEqualStrings(prefix ++ "\n", tok.payload.str.bytes);
}

test "escaped string lexer fits a long verbatim suffix in the decoded length" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    const suffix = &@as([4096]u8, @splat('a'));
    const expected = "\n" ++ suffix;
    var storage: [expected.len]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var lx = QjsLexer.init(fixed.allocator(), env.rt.atoms, "'\\n" ++ suffix ++ "'");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expect(tok.payload.str.contains_escape);
    try std.testing.expectEqualStrings(expected, tok.payload.str.bytes);
}

test "M3.1 F4: string lexer preserves lone surrogate escapes as code units" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("\"\\uD800\"");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.Kind.string, tok.kind);
    try std.testing.expectEqualStrings("\xED\xA0\x80", tok.payload.str.bytes);
}

test "F1.2: line continuation in string and \\0 NUL escape" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("'foo\\\nbar\\0z'");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.Kind.string, tok.kind);
    const want = "foobar\x00z";
    try std.testing.expectEqualStrings(want, tok.payload.str.bytes);
}

test "F1.2: legacy octal in strict mode is rejected" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("'\\1'");
    lx.is_strict_mode = true;
    const tok_or_err = lx.next();
    try std.testing.expectError(error.LegacyOctalInStrictMode, tok_or_err);
}

test "G1/P0: template legacy octal escapes mark cooked value invalid" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var zero_digit = env.lexer("`\\00`");
    var zero_digit_tok = try zero_digit.next();
    defer freeToken(&zero_digit, &zero_digit_tok);
    try std.testing.expect(zero_digit_tok.payload.str.cooked_invalid);

    var non_zero = env.lexer("`\\1`");
    var non_zero_tok = try non_zero.next();
    defer freeToken(&non_zero, &non_zero_tok);
    try std.testing.expect(non_zero_tok.payload.str.cooked_invalid);

    var eight = env.lexer("`\\8`");
    var eight_tok = try eight.next();
    defer freeToken(&eight, &eight_tok);
    try std.testing.expect(eight_tok.payload.str.cooked_invalid);
}

test "F1.2: template head/middle/tail produce TemplatePart classification" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("`a${1}b${2}c`");
    var head = try lx.next();
    defer freeToken(&lx, &head);
    try std.testing.expectEqual(t.Kind.template, head.kind);
    try std.testing.expectEqual(t.TemplatePart.head, head.payload.str.template.?);
    try std.testing.expectEqualStrings("a", head.payload.str.bytes);

    // Substitution: parser would consume `1` and `}`. Skip the number here.
    var num1 = try lx.next();
    defer freeToken(&lx, &num1);
    try std.testing.expectEqual(t.Kind.number, num1.kind);

    // After the parser sees the closing `}`, it asks for the next part.
    var middle = try lx.nextTemplatePart();
    defer freeToken(&lx, &middle);
    try std.testing.expectEqual(t.TemplatePart.middle, middle.payload.str.template.?);
    try std.testing.expectEqualStrings("b", middle.payload.str.bytes);

    var num2 = try lx.next();
    defer freeToken(&lx, &num2);
    try std.testing.expectEqual(t.Kind.number, num2.kind);

    var tail = try lx.nextTemplatePart();
    defer freeToken(&lx, &tail);
    try std.testing.expectEqual(t.TemplatePart.tail, tail.payload.str.template.?);
    try std.testing.expectEqualStrings("c", tail.payload.str.bytes);
}

test "F1.2: no-substitution template" {
    var env = try LexerTestEnv.init();
    defer env.deinit();
    var lx = env.lexer("`hello`");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.TemplatePart.no_substitution, tok.payload.str.template.?);
    try std.testing.expectEqualStrings("hello", tok.payload.str.bytes);
    try std.testing.expectEqualStrings("hello", tok.payload.str.raw_bytes);
}

test "G1/P0: template token keeps raw escape bytes" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("`\\n`");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.TemplatePart.no_substitution, tok.payload.str.template.?);
    try std.testing.expectEqualStrings("\n", tok.payload.str.bytes);
    try std.testing.expectEqualStrings("\\n", tok.payload.str.raw_bytes);
}

test "G1/P0: template token normalizes raw CR line terminators" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("`\r\n\r`");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.TemplatePart.no_substitution, tok.payload.str.template.?);
    try std.testing.expectEqualStrings("\n\n", tok.payload.str.bytes);
    try std.testing.expectEqualStrings("\n\n", tok.payload.str.raw_bytes);
}

test "lexer ASCII identifier scan preserves columns at escapes, Unicode and EOF" {
    var env = try LexerTestEnv.init();
    defer env.deinit();
    var lx = env.lexer("abc12 defé x\\u0061\r\nend9");
    const Position = struct { kind: t.Kind, line: u32, column: u32 };
    for ([_]Position{
        .{ .kind = .ident, .line = 1, .column = 1 },
        .{ .kind = .ident, .line = 1, .column = 7 },
        .{ .kind = .ident, .line = 1, .column = 12 },
        .{ .kind = .ident, .line = 2, .column = 1 },
        .{ .kind = .eof, .line = 2, .column = 5 },
    }) |expected| {
        var tok = try lx.next();
        defer freeToken(&lx, &tok);
        try std.testing.expectEqual(expected.kind, tok.kind);
        try std.testing.expectEqual(expected.line, tok.line_num);
        try std.testing.expectEqual(expected.column, tok.col_num);
    }
}

test "template snapshots borrow unchanged source and own transformed bytes" {
    var env = try LexerTestEnv.init();
    defer env.deinit();
    const Case = struct {
        source: []const u8,
        cooked: []const u8,
        raw: []const u8,
        borrow_cooked: bool,
        borrow_raw: bool,
    };
    const cases = [_]Case{
        .{ .source = "`hé\n世界`", .cooked = "hé\n世界", .raw = "hé\n世界", .borrow_cooked = true, .borrow_raw = true },
        .{ .source = "`a\\nb`", .cooked = "a\nb", .raw = "a\\nb", .borrow_cooked = false, .borrow_raw = true },
        .{ .source = "`a\\\r\nb\rc`", .cooked = "ab\nc", .raw = "a\\\nb\nc", .borrow_cooked = false, .borrow_raw = false },
    };
    for (cases) |case| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
            fn run(allocator: std.mem.Allocator, environment: *LexerTestEnv, fixture: Case) !void {
                var lx = QjsLexer.init(allocator, environment.rt.atoms, fixture.source);
                var token = try lx.next();
                defer lx.freeToken(&token);
                var snapshot = try lx.dupToken(token);
                defer lx.freeToken(&snapshot);
                try std.testing.expectEqual(fixture.borrow_cooked, token.payload.str.bytes.ptr == fixture.source[1..].ptr);
                try std.testing.expectEqual(fixture.borrow_raw, token.payload.str.raw_bytes.ptr == fixture.source[1..].ptr);
                lx.freeToken(&token);
                try std.testing.expectEqualStrings(fixture.cooked, snapshot.payload.str.bytes);
                try std.testing.expectEqualStrings(fixture.raw, snapshot.payload.str.raw_bytes);
            }
        }.run, .{ &env, case });
    }
}

test "F1.2: regex literal exposes pattern and flags" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("/a[bc]\\/d/gi");
    var tok = try lx.rescanRegexp();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.Kind.regexp, tok.kind);
    try std.testing.expectEqualStrings("a[bc]\\/d", tok.payload.regexp.pattern);
    try std.testing.expectEqualStrings("gi", tok.payload.regexp.flags);
}

test "F1.2: regex literal may begin with equals after slash rescan" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("/=/g");
    var div_assign = try lx.next();
    defer freeToken(&lx, &div_assign);
    try std.testing.expectEqual(t.Kind.div_assign, div_assign.kind);

    var tok = try lx.rescanRegexp();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.Kind.regexp, tok.kind);
    try std.testing.expectEqualStrings("=", tok.payload.regexp.pattern);
    try std.testing.expectEqualStrings("g", tok.payload.regexp.flags);
}

// ---- F1.3 ------------------------------------------------------------

test "F1.3: private name keeps the # prefix in the atom" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("#secret");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.Kind.private_name, tok.kind);
    try std.testing.expectEqualStrings("#secret", env.rt.atoms.name(tok.payload.ident.atom).?);
}

test "F1.3: unicode escape inside identifier is decoded into the atom" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("\\u0061sync");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.Kind.ident, tok.kind);
    try std.testing.expect(tok.payload.ident.has_escape);
    try std.testing.expectEqualStrings("async", env.rt.atoms.name(tok.payload.ident.atom).?);
}

test "F1.3: escaped keyword spelling is treated as identifier (per spec)" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("\\u0069f"); // \u0069f = "if"
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.Kind.ident, tok.kind); // not TOK_IF
    try std.testing.expectEqualStrings("if", env.rt.atoms.name(tok.payload.ident.atom).?);
}

test "F1.3: raw Unicode identifier start accepts ID_Start and rejects emoji" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var good = env.lexer("\xCF\x80");
    var good_tok = try good.next();
    defer freeToken(&good, &good_tok);
    try std.testing.expectEqual(t.Kind.ident, good_tok.kind);
    try std.testing.expectEqualStrings("\xCF\x80", env.rt.atoms.name(good_tok.payload.ident.atom).?);

    var bad = env.lexer("\xF0\x9F\x98\x80");
    try std.testing.expectError(error.InvalidIdentifier, bad.next());
}

// ---- F1.4 ------------------------------------------------------------

test "F1.4: got_lf is true after a LineTerminator and false otherwise" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("a b\nc");
    var a = try lx.next();
    defer freeToken(&lx, &a);
    try std.testing.expect(!lx.got_lf);

    var b = try lx.next();
    defer freeToken(&lx, &b);
    try std.testing.expect(!lx.got_lf);

    var c = try lx.next();
    defer freeToken(&lx, &c);
    try std.testing.expect(lx.got_lf);
}

test "F1.4: line_num and col_num are 1-based" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("a\n  b");
    var a = try lx.next();
    defer freeToken(&lx, &a);
    try std.testing.expectEqual(@as(u32, 1), a.line_num);
    try std.testing.expectEqual(@as(u32, 1), a.col_num);

    var b = try lx.next();
    defer freeToken(&lx, &b);
    try std.testing.expectEqual(@as(u32, 2), b.line_num);
    try std.testing.expectEqual(@as(u32, 3), b.col_num);
}

test "lexer comment runs preserve line breaks and token columns" {
    var env = try LexerTestEnv.init();
    defer env.deinit();
    const pad = "abcdefghijklmnop";
    const Case = struct { source: []const u8, line: u32, column: u32 };
    for ([_]Case{
        .{ .source = "/*" ++ pad ++ pad ++ "é*/    x", .line = 1, .column = 42 },
        .{ .source = "/*" ++ pad ++ "*\r\n" ++ pad ++ "*/\t x", .line = 2, .column = 21 },
        .{ .source = "//" ++ pad ++ "é\u{2028}  x", .line = 2, .column = 3 },
        .{ .source = "/*" ++ pad ++ "\u{2029}*/x", .line = 2, .column = 3 },
    }) |case| {
        var lx = env.lexer(case.source);
        var token = try lx.next();
        defer freeToken(&lx, &token);
        try std.testing.expectEqual(t.Kind.ident, token.kind);
        try std.testing.expectEqual(case.line, token.line_num);
        try std.testing.expectEqual(case.column, token.col_num);
        try std.testing.expectEqual(case.line > 1, lx.got_lf);
    }
    var lx = env.lexer("/*" ++ pad ++ pad);
    try std.testing.expectError(error.UnterminatedComment, lx.next());
}

// ---- comprehensive --------------------------------------------------

test "F1: end-to-end lex of a small program" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer(
        \\const x = 42;
        \\function f(a, b) { return a + b; }
        \\let s = "hi" + `world`;
        \\
    );

    const expected = [_]t.Kind{
        .kw_const,    .ident,  .assign,    .number,    .semicolon,
        .kw_function, .ident,  .lparen,    .ident,     .comma,
        .ident,       .rparen, .lbrace,    .kw_return, .ident,
        .plus,        .ident,  .semicolon, .rbrace,    .kw_let,
        .ident,       .assign, .string,    .plus,      .template,
        .semicolon,   .eof,
    };
    for (expected) |want| {
        var tok = try lx.next();
        defer freeToken(&lx, &tok);
        try std.testing.expectEqual(want, tok.kind);
    }
}

test "F1: HTML comments are stripped in script mode but rejected in module mode" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    {
        var lx = env.lexer("a <!-- comment\nb");
        var a = try lx.next();
        defer freeToken(&lx, &a);
        try std.testing.expectEqual(t.Kind.ident, a.kind);
        var b = try lx.next();
        defer freeToken(&lx, &b);
        try std.testing.expectEqual(t.Kind.ident, b.kind);
    }
    {
        var lx = env.lexer("a <!-- comment\nb");
        lx.is_module = true;
        var a = try lx.next();
        defer freeToken(&lx, &a);
        try std.testing.expectEqual(t.Kind.ident, a.kind);
        // In module mode `<` is a punctuator, so the next token is `<`.
        var lt = try lx.next();
        defer freeToken(&lx, &lt);
        try std.testing.expectEqual(t.Kind.lt, lt.kind);
    }
}

test "F1: hashbang at start of file is skipped, but not later" {
    var env = try LexerTestEnv.init();
    defer env.deinit();

    var lx = env.lexer("#!/usr/bin/env zjs\n42");
    var tok = try lx.next();
    defer freeToken(&lx, &tok);
    try std.testing.expectEqual(t.Kind.number, tok.kind);
}

const TestEnv = ParserTestEnv;
const ParserTestEnv = struct {
    rt: *engine.core.runtime.JSRuntime,
    realm: *core.RealmContext,

    fn init() !TestEnv {
        const rt = try engine.core.runtime.JSRuntime.create(std.testing.allocator, .{});
        errdefer rt.destroy();
        return .{
            .rt = rt,
            .realm = try core.RealmContext.create(rt, .{}),
        };
    }
    fn deinit(self: *TestEnv) void {
        self.realm.destroy();
        self.rt.destroy();
    }

    fn compileContext(self: *const TestEnv) parser.CompileContext {
        return .{ .realm = self.realm };
    }
};

/// Parser-only tests deliberately compile in a fresh bare realm so every
/// finalized FB exercises the production RealmRef owner without paying for or
/// depending on standard-global materialization.
fn compileForTest(rt: *core.JSRuntime, source: []const u8, options: parser.Options) !parser.Result {
    const realm = try core.RealmContext.create(rt, .{});
    defer realm.destroy();
    return parser.compile(.{ .realm = realm }, source, options);
}

/// A parser fragment lowered through the production finalizer. `fb` is the
/// GC-owned root artifact, rooted for the fixture's lifetime; the remaining
/// fields are the views the byte-sequence tests inspect. Fragment helpers
/// append a helper terminator so finalize can enforce the production CFG
/// invariant; `code` restores the fragment-only view those tests are written
/// against. These fixtures are never dispatched by the VM.
const Lowered = struct {
    fb: *engine.bytecode.FunctionBytecode,
    root: *Root,
    code: []const u8,
    constants: Constants,
    closure_var: []const engine.bytecode.function_bytecode.BytecodeClosureVar,
    vardefs: []const engine.bytecode.function_bytecode.BytecodeVarDef,
    /// Atom operands of `code`, in instruction order.
    atom_operands: []core.Atom,
    /// The module record the parse root produced, taken from the State
    /// exactly as `parser.compile` does.
    module_record: ?engine.bytecode.module.Record,

    const Root = struct {
        value: core.JSValue,
        scope: core.runtime.ValueRootScope(1),
    };

    pub const Constants = struct {
        values: []const core.JSValue,

        pub fn get(self: Constants, index: usize) ?core.JSValue {
            if (index >= self.values.len) return null;
            return self.values[index];
        }
    };

    const View = enum {
        /// Drop the helper terminator the fragment helpers append. An
        /// already-abrupt fragment (`return`, `throw`) makes lowering drop the
        /// unreachable terminator itself; its view needs no repair.
        fragment,
        /// The finalized body as published.
        body,
    };

    fn finalize(env: *TestEnv, state: *ParseState, view: View) !Lowered {
        const fd = &state.function_def;
        const artifacts = if (state.module_record) |*record|
            try engine.bytecode.pipeline.finalize.createModuleFunctionBytecode(fd, record, env.compileContext())
        else
            try engine.bytecode.pipeline.finalize.createFunctionBytecode(fd, env.compileContext());
        const fb = &artifacts[0];

        const root = try std.testing.allocator.create(Root);
        errdefer std.testing.allocator.destroy(root);
        root.* = .{ .value = core.JSValue.functionBytecode(&fb.header), .scope = .{} };
        root.scope = core.runtime.rootValues(.{&root.value});
        root.scope.activate(env.rt);
        errdefer root.scope.deactivate(env.rt);

        var code: []const u8 = fb.byteCode();
        if (view == .fragment and code.len != 0 and code[code.len - 1] == op.return_undef) {
            code = code[0 .. code.len - 1];
        }
        const atom_operands = try finalAtomOperands(code);
        errdefer std.testing.allocator.free(atom_operands);

        const module_record = state.takeModuleRecord();
        return .{
            .fb = fb,
            .root = root,
            .code = code,
            .constants = .{ .values = fb.cpoolSlice() },
            .closure_var = fb.closureVar(),
            .vardefs = fb.varDefs(),
            .atom_operands = atom_operands,
            .module_record = module_record,
        };
    }

    pub fn deinit(self: *Lowered, rt: *core.JSRuntime) void {
        std.testing.allocator.free(self.atom_operands);
        if (self.module_record) |*record| record.deinit();
        self.root.scope.deactivate(rt);
        std.testing.allocator.destroy(self.root);
        self.* = undefined;
    }
};

/// Atom operands of final-form `code`, in instruction order: the atom-owner
/// sequence the byte-sequence tests pin.
fn finalAtomOperands(code: []const u8) ![]core.Atom {
    var atoms: std.ArrayList(core.Atom) = .empty;
    errdefer atoms.deinit(std.testing.allocator);
    var pc: u32 = 0;
    while (pc < code.len) {
        const h = try engine.bytecode.opcode.decode.headerAt(.final, code, pc);
        if (h.hasAtom()) {
            const layout = h.layout();
            const offset = layout.slots[layout.atom_slot.?].offset.?;
            const raw = std.mem.readInt(u32, code[h.payload_pc() + offset ..][0..4], .little);
            try atoms.append(std.testing.allocator, atom.Atom.fromRaw(raw));
        }
        pc = h.next_pc();
    }
    return atoms.toOwnedSlice(std.testing.allocator);
}

/// Helper: parse `src` as an expression, run the production finalizer, and
/// return the lowered root for byte-sequence comparison. Raw parser output
/// contains scope_get_var/scope_put_var and other Phase 1 temp opcodes; the
/// finalizer lowers them to the final shapes the tests assert against
/// (including get_loc/put_loc for vars in `function_def.vars`).
fn parseExpr(env: *TestEnv, src: []const u8) !Lowered {
    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, src);
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    try parser_core.parseExpr(&state);
    try state.emitReturnUndefined();
    return Lowered.finalize(env, &state, .fragment);
}

fn parseExprWithTopLevelChildren(env: *TestEnv, src: []const u8) !Lowered {
    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, src);
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureScriptRoot(&state);
    try parser_core.parseExpr(&state);
    try state.emitReturnUndefined();
    return Lowered.finalize(env, &state, .fragment);
}

fn parseExprStrict(env: *TestEnv, src: []const u8) !Lowered {
    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, src);
    lex.is_strict_mode = true;
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureScriptRoot(&state);
    state.is_strict = true;
    state.function_def.is_strict_mode = true;
    try parser_core.parseExpr(&state);
    try state.emitReturnUndefined();
    return Lowered.finalize(env, &state, .fragment);
}

/// Helper: parse `src` as a statement, run the production finalizer, and
/// return the lowered root for byte-sequence comparison.
fn parseStatement(env: *TestEnv, src: []const u8) !Lowered {
    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, src);
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureScriptRoot(&state);
    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    try state.emitReturnUndefined();
    return Lowered.finalize(env, &state, .fragment);
}

fn parseTSStatement(env: *TestEnv, src: []const u8) !Lowered {
    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, src);
    defer lex.deinit();
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureScriptRoot(&state);
    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    try state.emitReturnUndefined();
    return Lowered.finalize(env, &state, .fragment);
}

fn parseTSProgram(env: *TestEnv, src: []const u8) !Lowered {
    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, src);
    defer lex.deinit();
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    state.typescript = true;
    test_entry.configureScriptRoot(&state);
    try state.beginProgramEmission();
    try parser_core.parseDirectives(&state);
    try parser_core.parseProgramStatements(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    try state.emitReturnUndefined();
    return Lowered.finalize(env, &state, .fragment);
}

fn parseStatementWithTopLevelChildren(env: *TestEnv, src: []const u8) !Lowered {
    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, src);
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureScriptRoot(&state);
    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    try state.emitReturnUndefined();
    return Lowered.finalize(env, &state, .fragment);
}

fn parseModuleStatement(env: *TestEnv, src: []const u8) !Lowered {
    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, src);
    lex.is_module = true;
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureModuleRoot(&state);
    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    try state.emitReturnUndefined();
    return Lowered.finalize(env, &state, .fragment);
}

fn parseModuleRefStatement(env: *TestEnv, src: []const u8) !Lowered {
    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, src);
    lex.is_module = true;
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureModuleRoot(&state);
    try state.beginProgramEmission();
    try parser_core.parseProgramStatements(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    try state.emitReturnUndefined();
    return Lowered.finalize(env, &state, .fragment);
}

fn moduleBodyStart(code: []const u8) !usize {
    if (code.len < 3 or code[0] != op.push_this) return error.TestExpectedEqual;
    const target: isize = switch (code[1]) {
        op.if_false8 => 2 + @as(i8, @bitCast(code[2])),
        op.if_false => blk: {
            if (code.len < 6) return error.TestExpectedEqual;
            break :blk 2 + std.mem.readInt(i32, code[2..6], .little);
        },
        else => return error.TestExpectedEqual,
    };
    if (target < 0 or target > code.len) return error.TestExpectedEqual;
    return @intCast(target);
}

fn moduleRecord(function: *const Lowered) !*const engine.bytecode.module.Record {
    if (function.module_record) |*record| return record;
    return error.TestExpectedEqual;
}

fn rootCode(function: anytype) []const u8 {
    const T = @TypeOf(function);
    if (comptime T == *const parser.Result or T == *parser.Result) return function.byteCode();
    if (comptime T == *const engine.bytecode.FunctionBytecode or T == *engine.bytecode.FunctionBytecode) return function.byteCode();
    return function.code;
}

fn rootConstants(function: anytype) []const core.JSValue {
    const T = @TypeOf(function);
    if (comptime T == *const parser.Result or T == *parser.Result) return function.constants();
    if (comptime T == *const engine.bytecode.FunctionBytecode or T == *engine.bytecode.FunctionBytecode) return function.cpoolSlice();
    return function.constants.values;
}

fn rootClosureVars(function: anytype) []const engine.bytecode.function_bytecode.BytecodeClosureVar {
    const T = @TypeOf(function);
    if (comptime T == *const parser.Result or T == *parser.Result) return function.closureVars();
    return function.closure_var;
}

fn rootVarDefs(function: anytype) []const engine.bytecode.function_bytecode.BytecodeVarDef {
    const T = @TypeOf(function);
    if (comptime T == *const parser.Result or T == *parser.Result) return function.varDefs();
    if (comptime T == *const engine.bytecode.FunctionBytecode or T == *engine.bytecode.FunctionBytecode) {
        return function.varDefs();
    }
    return function.vardefs;
}

fn expectAtomName(env: *TestEnv, atom_id: engine.core.Atom, expected: []const u8) !void {
    const name = env.rt.atoms.name(atom_id) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(expected, name);
}

fn functionBytecodeFromValue(value: engine.core.JSValue) ?*const engine.bytecode.FunctionBytecode {
    if (!value.is(.function_bytecode)) return null;
    const header = value.functionBytecodeHeader() orelse return null;
    return @fieldParentPtr("header", header);
}

fn expectNoGlobalArgumentsVarOpcode(function: *const engine.bytecode.FunctionBytecode) !void {
    const code = function.byteCode();
    const closure_vars = function.closureVar();
    var pc: usize = 0;
    while (pc < code.len) {
        const opc = code[pc];
        const size = engine.bytecode.opcode.sizeOf(opc);
        try std.testing.expect(size != 0 and pc + size <= code.len);
        switch (opc) {
            op.get_var, op.get_var_undef, op.put_var, op.put_var_init => {
                const ref_idx = std.mem.readInt(u16, code[pc + 1 ..][0..2], .little);
                try std.testing.expect(ref_idx < closure_vars.len);
                try std.testing.expect(closure_vars[ref_idx].var_name != core.atom.ids.arguments);
            },
            else => {},
        }
        pc += size;
    }

    for (function.cpoolSlice()) |value| {
        const child = functionBytecodeFromValue(value) orelse continue;
        try expectNoGlobalArgumentsVarOpcode(child);
    }
}

fn expectFunctionConstant(function: anytype, index: usize) !*const engine.bytecode.FunctionBytecode {
    const constants = rootConstants(function);
    try std.testing.expect(index < constants.len);
    return functionBytecodeFromValue(constants[index]) orelse error.TestExpectedEqual;
}

fn findFunctionConstantNamed(
    function: anytype,
    rt: *core.JSRuntime,
    expected_name: []const u8,
) ?*const engine.bytecode.FunctionBytecode {
    for (rootConstants(function)) |value| {
        const child = functionBytecodeFromValue(value) orelse continue;
        if (std.mem.eql(u8, rt.atoms.name(child.func_name) orelse "", expected_name)) return child;
    }
    return null;
}

fn countFunctionConstantsNamed(
    function: anytype,
    rt: *core.JSRuntime,
    expected_name: []const u8,
) usize {
    var count: usize = 0;
    for (rootConstants(function)) |value| {
        const child = functionBytecodeFromValue(value) orelse continue;
        if (std.mem.eql(u8, rt.atoms.name(child.func_name) orelse "", expected_name)) count += 1;
    }
    return count;
}

fn globalDeclarationClosureNamed(
    function: anytype,
    rt: *core.JSRuntime,
    expected_name: []const u8,
) ?*const engine.bytecode.function_bytecode.BytecodeClosureVar {
    const closure_vars = rootClosureVars(function);
    for (closure_vars, 0..) |cv, idx| {
        if (cv.closureType() != .global_decl) continue;
        if (std.mem.eql(u8, rt.atoms.name(cv.var_name) orelse "", expected_name)) return &closure_vars[idx];
    }
    return null;
}

fn declarationClosureNamed(
    function: anytype,
    rt: *core.JSRuntime,
    expected_name: []const u8,
) ?*const engine.bytecode.function_bytecode.BytecodeClosureVar {
    const closure_vars = rootClosureVars(function);
    for (closure_vars, 0..) |cv, idx| {
        if (cv.closureType() != .global_decl and cv.closureType() != .module_decl) continue;
        if (std.mem.eql(u8, rt.atoms.name(cv.var_name) orelse "", expected_name)) return &closure_vars[idx];
    }
    return null;
}

fn globalDeclarationClosureCount(function: anytype) usize {
    var count: usize = 0;
    for (rootClosureVars(function)) |cv| {
        if (cv.closureType() == .global_decl) count += 1;
    }
    return count;
}

fn varDefNamed(
    function: anytype,
    rt: *core.JSRuntime,
    expected_name: []const u8,
) ?*const engine.bytecode.function_bytecode.BytecodeVarDef {
    const vardefs = rootVarDefs(function);
    for (vardefs, 0..) |vd, idx| {
        if (std.mem.eql(u8, rt.atoms.name(vd.var_name) orelse "", expected_name)) {
            return &vardefs[idx];
        }
    }
    return null;
}

fn countPutVarRefStores(code: []const u8) usize {
    return countOpcode(code, op.put_var_ref) +
        countOpcode(code, op.put_var_ref0) +
        countOpcode(code, op.put_var_ref1) +
        countOpcode(code, op.put_var_ref2) +
        countOpcode(code, op.put_var_ref3);
}

fn countCheckedPutVarRefStores(code: []const u8) usize {
    return countOpcode(code, op.put_var_ref_check) +
        countOpcode(code, op.put_var_ref_check_init);
}

fn countSetVarRefStores(code: []const u8) usize {
    return countOpcode(code, op.set_var_ref) +
        countOpcode(code, op.set_var_ref0) +
        countOpcode(code, op.set_var_ref1) +
        countOpcode(code, op.set_var_ref2) +
        countOpcode(code, op.set_var_ref3);
}

fn countDynEnvProbe(code: []const u8, kind: engine.bytecode.opcode.dyn_env.ProbeKind) usize {
    var count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const size = engine.bytecode.opcode.sizeOf(code[pc]);
        if (size == 0 or size > code.len - pc) break;
        if (code[pc] == op.dyn_env_probe) {
            if (engine.bytecode.opcode.dyn_env.decode(code[pc + 9])) |flags| {
                if (flags.kind == kind) count += 1;
            }
        }
        pc += size;
    }
    return count;
}

fn countDynEnvProbeInFunctionBytecode(
    fb: *const engine.bytecode.FunctionBytecode,
    kind: engine.bytecode.opcode.dyn_env.ProbeKind,
) usize {
    var count = countDynEnvProbe(fb.byteCode(), kind);
    for (fb.cpoolSlice()) |value| {
        if (functionBytecodeFromValue(value)) |child| {
            count += countDynEnvProbeInFunctionBytecode(child, kind);
        }
    }
    return count;
}

fn countDynEnvProbeRecursive(function: anytype, kind: engine.bytecode.opcode.dyn_env.ProbeKind) usize {
    var count = countDynEnvProbe(rootCode(function), kind);
    for (rootConstants(function)) |value| {
        if (functionBytecodeFromValue(value)) |fb| {
            count += countDynEnvProbeInFunctionBytecode(fb, kind);
        }
    }
    return count;
}

fn countOpcodeInFunctionBytecode(fb: *const engine.bytecode.FunctionBytecode, opcode: u8) usize {
    var count = countOpcode(fb.byteCode(), opcode);
    for (fb.cpoolSlice()) |value| {
        if (functionBytecodeFromValue(value)) |child| {
            count += countOpcodeInFunctionBytecode(child, opcode);
        }
    }
    return count;
}

fn countOpcodeRecursive(function: anytype, opcode: u8) usize {
    var count = countOpcode(rootCode(function), opcode);
    for (rootConstants(function)) |value| {
        if (functionBytecodeFromValue(value)) |fb| {
            count += countOpcodeInFunctionBytecode(fb, opcode);
        }
    }
    return count;
}

fn countDefineClassNamedInCode(
    rt: *core.JSRuntime,
    code: []const u8,
    opcode_id: u8,
    expected_name: []const u8,
) usize {
    var count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const size = engine.bytecode.opcode.sizeOf(code[pc]);
        if (size == 0 or size > code.len - pc) break;
        if (code[pc] == opcode_id) {
            const atom_id = atom.Atom.fromRaw(std.mem.readInt(u32, code[pc + 1 ..][0..4], .little));
            if (std.mem.eql(u8, rt.atoms.name(atom_id) orelse "", expected_name)) count += 1;
        }
        pc += size;
    }
    return count;
}

fn countDefineClassNamedInFunctionBytecode(
    rt: *core.JSRuntime,
    function: *const engine.bytecode.FunctionBytecode,
    opcode_id: u8,
    expected_name: []const u8,
) usize {
    var count = countDefineClassNamedInCode(rt, function.byteCode(), opcode_id, expected_name);
    for (function.cpoolSlice()) |value| {
        const child = functionBytecodeFromValue(value) orelse continue;
        count += countDefineClassNamedInFunctionBytecode(rt, child, opcode_id, expected_name);
    }
    return count;
}

fn countDefineClassNamedRecursive(
    function: anytype,
    rt: *core.JSRuntime,
    opcode_id: u8,
    expected_name: []const u8,
) usize {
    var count = countDefineClassNamedInCode(rt, rootCode(function), opcode_id, expected_name);
    for (rootConstants(function)) |value| {
        const child = functionBytecodeFromValue(value) orelse continue;
        count += countDefineClassNamedInFunctionBytecode(rt, child, opcode_id, expected_name);
    }
    return count;
}

fn countSemanticOpcodeInFunctionBytecode(
    fb: *const engine.bytecode.FunctionBytecode,
    opcode_id: u8,
) usize {
    var count = countSemanticOpcode(fb.byteCode(), opcode_id);
    for (fb.cpoolSlice()) |value| {
        if (functionBytecodeFromValue(value)) |child|
            count += countSemanticOpcodeInFunctionBytecode(child, opcode_id);
    }
    return count;
}

fn countSemanticOpcodeRecursive(function: anytype, opcode_id: u8) usize {
    var count = countSemanticOpcode(rootCode(function), opcode_id);
    for (rootConstants(function)) |value| {
        if (functionBytecodeFromValue(value)) |fb|
            count += countSemanticOpcodeInFunctionBytecode(fb, opcode_id);
    }
    return count;
}

fn countVarRefStoresRecursive(function: anytype) usize {
    var count: usize = 0;
    inline for ([_]u8{
        op.put_var_ref,
        op.put_var_ref_check,
        op.put_var_ref_check_init,
        op.put_var_ref0,
        op.put_var_ref1,
        op.put_var_ref2,
        op.put_var_ref3,
        op.set_var_ref,
        op.set_var_ref0,
        op.set_var_ref1,
        op.set_var_ref2,
        op.set_var_ref3,
    }) |opcode_id| {
        count += countOpcodeRecursive(function, opcode_id);
    }
    return count;
}

fn expectOpcode(code: []const u8, opcode: u8) !void {
    try std.testing.expect(countOpcode(code, opcode) > 0);
}

fn expectOpcodeSequence(code: []const u8, expected: []const u8) !void {
    var pc: usize = 0;
    for (expected) |opcode_id| {
        try std.testing.expect(pc < code.len);
        try std.testing.expectEqual(opcode_id, code[pc]);
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        try std.testing.expect(size != 0);
        pc += size;
    }
    try std.testing.expectEqual(code.len, pc);
}

fn semanticOpcodeForTest(op_id: u8) u8 {
    if (op_id >= op.push_minus1 and op_id <= op.push_7) return op.push_i32;
    if (op_id >= op.get_loc0 and op_id <= op.get_loc3) return op.get_loc;
    if (op_id >= op.put_loc0 and op_id <= op.put_loc3) return op.put_loc;
    if (op_id >= op.set_loc0 and op_id <= op.set_loc3) return op.set_loc;
    if (op_id >= op.get_arg0 and op_id <= op.get_arg3) return op.get_arg;
    if (op_id >= op.put_arg0 and op_id <= op.put_arg3) return op.put_arg;
    if (op_id >= op.set_arg0 and op_id <= op.set_arg3) return op.set_arg;
    if (op_id >= op.get_var_ref0 and op_id <= op.get_var_ref3) return op.get_var_ref;
    if (op_id >= op.put_var_ref0 and op_id <= op.put_var_ref3) return op.put_var_ref;
    if (op_id >= op.set_var_ref0 and op_id <= op.set_var_ref3) return op.set_var_ref;
    if (op_id >= op.call0 and op_id <= op.call3) return op.call;
    return switch (op_id) {
        op.push_i8, op.push_i16 => op.push_i32,
        op.push_const8 => op.push_const,
        op.fclosure8 => op.fclosure,
        op.push_empty_string => op.push_atom_value,
        op.get_loc8 => op.get_loc,
        op.put_loc8, op.put_loc8_get_loc8 => op.put_loc,
        op.get_loc0_field, op.get_loc2_field => op.get_loc,
        op.push_this_put_loc0 => op.push_this,
        op.cmp_if_false8 => op.lt,
        op.eq_if_false8 => op.eq,
        op.get_field2_call_method => op.get_field2,
        op.set_loc8 => op.set_loc,
        op.get_length => op.get_field,
        op.if_false8 => op.if_false,
        op.if_true8 => op.if_true,
        op.goto8, op.goto16 => op.goto,
        else => op_id,
    };
}

fn expectSemanticOpcodeAt(code: []const u8, pc: usize, expected: u8) !void {
    try std.testing.expect(pc < code.len);
    try std.testing.expectEqual(expected, semanticOpcodeForTest(code[pc]));
}

fn expectSemanticOpcodeSequence(code: []const u8, expected: []const u8) !void {
    var pc: usize = 0;
    for (expected) |opcode_id| {
        try expectSemanticOpcodeAt(code, pc, opcode_id);
        const size = engine.bytecode.opcode.sizeOf(code[pc]);
        try std.testing.expect(size != 0 and size <= code.len - pc);
        pc += size;
    }
    try std.testing.expectEqual(code.len, pc);
}

fn firstSemanticOpcodeOffset(code: []const u8, expected: u8) ?usize {
    var pc: usize = 0;
    while (pc < code.len) {
        const size = engine.bytecode.opcode.sizeOf(code[pc]);
        if (size == 0 or size > code.len - pc) return null;
        if (semanticOpcodeForTest(code[pc]) == expected) return pc;
        pc += size;
    }
    return null;
}

fn countSemanticOpcode(code: []const u8, expected: u8) usize {
    var count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const size = engine.bytecode.opcode.sizeOf(code[pc]);
        if (size == 0 or size > code.len - pc) break;
        count += @intFromBool(semanticOpcodeForTest(code[pc]) == expected);
        pc += size;
    }
    return count;
}

fn integerPushValueAtOpcode(code: []const u8, pc: usize) ?i32 {
    if (pc >= code.len) return null;
    const op_id = code[pc];
    if (op_id >= op.push_minus1 and op_id <= op.push_7)
        return @as(i32, op_id) - @as(i32, op.push_0);
    return switch (op_id) {
        op.push_i8 => @as(i8, @bitCast(code[pc + 1])),
        op.push_i16 => std.mem.readInt(i16, code[pc + 1 ..][0..2], .little),
        op.push_i32 => std.mem.readInt(i32, code[pc + 1 ..][0..4], .little),
        else => null,
    };
}

fn countIntegerPushValue(code: []const u8, expected: i32) usize {
    var count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const size = engine.bytecode.opcode.sizeOf(code[pc]);
        if (size == 0 or size > code.len - pc) break;
        if (integerPushValueAtOpcode(code, pc)) |value|
            count += @intFromBool(value == expected);
        pc += size;
    }
    return count;
}

fn slotIndexAtOpcode(code: []const u8, pc: usize) ?u16 {
    if (pc >= code.len) return null;
    const op_id = code[pc];
    inline for (.{
        .{ op.get_loc0, op.get_loc3 },
        .{ op.put_loc0, op.put_loc3 },
        .{ op.set_loc0, op.set_loc3 },
        .{ op.get_arg0, op.get_arg3 },
        .{ op.put_arg0, op.put_arg3 },
        .{ op.set_arg0, op.set_arg3 },
        .{ op.get_var_ref0, op.get_var_ref3 },
        .{ op.put_var_ref0, op.put_var_ref3 },
        .{ op.set_var_ref0, op.set_var_ref3 },
    }) |bounds| {
        if (op_id >= bounds[0] and op_id <= bounds[1]) return op_id - bounds[0];
    }
    return switch (engine.bytecode.opcode.formatOf(op_id)) {
        .loc8 => code[pc + 1],
        .loc, .arg, .var_ref => std.mem.readInt(u16, code[pc + 1 ..][0..2], .little),
        else => null,
    };
}

fn labelTargetAtOpcode(code: []const u8, pc: usize) ?usize {
    if (pc >= code.len) return null;
    const operand_pc = switch (engine.bytecode.opcode.formatOf(code[pc])) {
        .label, .label8, .label16, .label_u16 => pc + 1,
        .atom_label_u8, .atom_label_u16 => pc + 5,
        else => return null,
    };
    const relative: i64 = switch (engine.bytecode.opcode.formatOf(code[pc])) {
        .label8 => @as(i8, @bitCast(code[operand_pc])),
        .label16 => std.mem.readInt(i16, code[operand_pc..][0..2], .little),
        .label, .label_u16, .atom_label_u8, .atom_label_u16 => std.mem.readInt(i32, code[operand_pc..][0..4], .little),
        else => return null,
    };
    const target = std.math.add(i64, @intCast(operand_pc), relative) catch return null;
    if (target < 0 or target > code.len) return null;
    return @intCast(target);
}

fn readU16AtOpcode(code: []const u8, op_offset: usize) u16 {
    return std.mem.readInt(u16, code[op_offset + 1 ..][0..2], .little);
}

fn readConstIndexAtOpcode(code: []const u8, op_offset: usize) u32 {
    return switch (code[op_offset]) {
        op.push_const8, op.fclosure8 => code[op_offset + 1],
        op.push_const, op.fclosure => readU32(code, op_offset + 1),
        else => unreachable,
    };
}

fn expectOpcodeRecursive(function: anytype, opcode: u8) !void {
    try std.testing.expect(countOpcodeRecursive(function, opcode) > 0);
}

fn expectModuleRecordCounts(
    record: *const engine.bytecode.module.Record,
    requests: usize,
    imports: usize,
    exports: usize,
    indirect_exports: usize,
    star_exports: usize,
) !void {
    try std.testing.expectEqual(requests, record.requests.len);
    try std.testing.expectEqual(imports, record.imports.len);
    try std.testing.expectEqual(exports, record.exports.len);
    try std.testing.expectEqual(indirect_exports, record.indirect_exports.len);
    try std.testing.expectEqual(star_exports, record.star_exports.len);
    try std.testing.expectEqual(@as(usize, 0), record.import_attributes.len);
}

fn expectModuleRequest(env: *TestEnv, record: *const engine.bytecode.module.Record, index: usize, module_name: []const u8) !void {
    try expectAtomName(env, record.requests[index].module_name, module_name);
}

fn expectModuleImport(
    env: *TestEnv,
    record: *const engine.bytecode.module.Record,
    index: usize,
    request_index: u32,
    import_name: []const u8,
    local_name: []const u8,
) !void {
    const entry = record.imports[index];
    try std.testing.expectEqual(request_index, entry.request_index);
    try expectAtomName(env, entry.import_name, import_name);
    try expectAtomName(env, entry.local_name, local_name);
}

fn expectModuleExport(
    env: *TestEnv,
    record: *const engine.bytecode.module.Record,
    index: usize,
    export_name: []const u8,
    local_name: []const u8,
) !void {
    const entry = record.exports[index];
    try expectAtomName(env, entry.export_name, export_name);
    try expectAtomName(env, entry.local_name, local_name);
}

fn expectModuleIndirectExport(
    env: *TestEnv,
    record: *const engine.bytecode.module.Record,
    index: usize,
    request_index: u32,
    export_name: []const u8,
    import_name: []const u8,
) !void {
    const entry = record.indirect_exports[index];
    try std.testing.expectEqual(request_index, entry.request_index);
    try expectAtomName(env, entry.export_name, export_name);
    try expectAtomName(env, entry.import_name, import_name);
}

fn expectModuleStarExport(
    record: *const engine.bytecode.module.Record,
    index: usize,
    request_index: u32,
) !void {
    const entry = record.star_exports[index];
    try std.testing.expectEqual(request_index, entry.request_index);
}

fn parseFunctionBodyStatement(env: *TestEnv, src: []const u8) !Lowered {
    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, src);
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    state.return_depth = 1;
    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    return Lowered.finalize(env, &state, .body);
}

/// Same single-statement harness, but the synthesized function is strict —
/// the strict-only PTC fold in resolve_labels keys off `fd.is_strict_mode`.
fn parseStrictFunctionBodyStatement(env: *TestEnv, src: []const u8) !Lowered {
    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, src);
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    state.return_depth = 1;
    state.function_def.is_strict_mode = true;
    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    return Lowered.finalize(env, &state, .body);
}

fn expectParseStatementError(env: *TestEnv, src: []const u8) !void {
    if (parseStatement(env, src)) |fn_bc_result| {
        var fn_bc = fn_bc_result;
        fn_bc.deinit(env.rt);
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(error.UnexpectedToken, err);
    }
}

test "parser accepts binding and assignment patterns nested past 256 levels" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    // prefix, opener, closer, suffix: a binding, an assignment and a
    // for-of pattern, each 300 levels deep around `a`.
    for ([_][4][]const u8{
        .{ "const ", "[", "]", " = s;" },
        .{ "let a; (", "{x:", "}", " = s);" },
        .{ "for (const ", "[", "]", " of s);" },
    }) |shape| {
        var source: ByteList = .empty;
        defer source.deinit(std.testing.allocator);
        try source.appendSlice(std.testing.allocator, shape[0]);
        for (0..300) |_| try source.appendSlice(std.testing.allocator, shape[1]);
        try source.append(std.testing.allocator, 'a');
        for (0..300) |_| try source.appendSlice(std.testing.allocator, shape[2]);
        try source.appendSlice(std.testing.allocator, shape[3]);
        var function = try parseStatement(&env, source.items);
        defer function.deinit(env.rt);
    }
}

test "parser accepts computed public class fields" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var function = try parseStatement(&env, "class C { [\"x\"] = 1; }");
    defer function.deinit(env.rt);
}

/// Read a u32 in little-endian from `bytes` starting at `offset`.
fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readI32(bytes: []const u8, offset: usize) i32 {
    return std.mem.readInt(i32, bytes[offset..][0..4], .little);
}

fn readRelTarget32(bytes: []const u8, op_offset: usize) usize {
    const operand_offset = op_offset + 1;
    const diff: i64 = switch (engine.bytecode.opcode.formatOf(bytes[op_offset])) {
        .label8 => @as(i64, std.mem.readInt(i8, bytes[operand_offset..][0..1], .little)),
        .label16 => @as(i64, std.mem.readInt(i16, bytes[operand_offset..][0..2], .little)),
        .label => @as(i64, readI32(bytes, operand_offset)),
        else => unreachable,
    };
    return @intCast(@as(i64, @intCast(operand_offset)) + @as(i64, diff));
}

/// Cold-plane counterpart: reclaimed opcodes are encoded as `{using, sub}`,
/// so presence checks scan for the pair.
fn countSubOpcode(code: []const u8, sub: u8) usize {
    var count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode_id = code[pc];
        if (opcode_id == op.ext0 and pc + 1 < code.len and code[pc + 1] == sub) count += 1;
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        if (size == 0) break;
        pc += size;
    }
    return count;
}

/// Byte offset of the first carrier instruction with the given sub tag,
/// walked on instruction boundaries. C0 moved to_propkey behind the
/// carrier, so final-stream assertions locate residents this way instead
/// of scanning for a direct id.
fn subOpcodeOffset(code: []const u8, sub: u8) ?usize {
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode_id = code[pc];
        if (opcode_id == op.ext0 and pc + 1 < code.len and code[pc + 1] == sub) return pc;
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        if (size == 0) break;
        pc += size;
    }
    return null;
}

fn countOpcode(code: []const u8, opcode: u8) usize {
    var count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode_id = code[pc];
        if (opcode_id == opcode) count += 1;
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        if (size == 0) break;
        pc += size;
    }
    return count;
}

fn firstOpcodeOffset(code: []const u8, opcode: u8) ?usize {
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode_id = code[pc];
        if (opcode_id == opcode) return pc;
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        if (size == 0 or pc + size > code.len) return null;
        pc += size;
    }
    return null;
}

fn countSpecialObjectSubtype(code: []const u8, subtype: u8) usize {
    var count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode_id = code[pc];
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        if (size == 0 or pc + size > code.len) break;
        if (opcode_id == op.special_object and size > 1 and code[pc + 1] == subtype) count += 1;
        pc += size;
    }
    return count;
}

fn countVarOpcodeForAtom(function: anytype, opcode: u8, atom_id: core.Atom) usize {
    const code = rootCode(function);
    const closure_vars = rootClosureVars(function);
    var count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode_id = code[pc];
        if (opcode_id == opcode and pc + 3 <= code.len) {
            const ref_idx = readU16AtOpcode(code, pc);
            if (ref_idx < closure_vars.len and closure_vars[ref_idx].var_name == atom_id) count += 1;
        }
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        if (size == 0) break;
        pc += size;
    }
    return count;
}

fn hasAnyOpcode(code: []const u8, opcodes: []const u8) bool {
    for (opcodes) |opcode_id| {
        if (countOpcode(code, opcode_id) > 0) return true;
    }
    return false;
}

// ---- F4 first slice -------------------------------------------------

test "F4: number literal lowers to short integer form" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "42");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 2), fn_bc.code.len);
    try std.testing.expectEqual(op.push_i8, fn_bc.code[0]);
    try std.testing.expectEqual(@as(u8, 42), fn_bc.code[1]);
}

test "F4: number literal with non-integer value lowers to push_const" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "3.5");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 2), fn_bc.code.len);
    try std.testing.expectEqual(op.push_const8, fn_bc.code[0]);
    const idx = readConstIndexAtOpcode(fn_bc.code, 0);
    const value = fn_bc.constants.get(idx).?;
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), value.as(.float64).?, 0.0001);
}

test "F4: large bigint literal lowers to constant pool value" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "0x100000000n");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 2), fn_bc.code.len);
    try std.testing.expectEqual(op.push_const8, fn_bc.code[0]);
    const idx = readConstIndexAtOpcode(fn_bc.code, 0);
    const value = fn_bc.constants.get(idx).?;
    try std.testing.expect(value.isBigInt());
}

test "W5: signed bigint-i32 neg matches QuickJS final bytecode boundaries" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const inline_cases = [_]struct {
        source: []const u8,
        expected: i32,
    }{
        .{ .source = "-(0n)", .expected = 0 },
        .{ .source = "-1n", .expected = -1 },
        .{ .source = "-(1n)", .expected = -1 },
        .{ .source = "-(2147483647n)", .expected = -2147483647 },
    };
    for (inline_cases) |case| {
        var fn_bc = try parseExpr(&env, case.source);
        defer fn_bc.deinit(env.rt);

        try std.testing.expectEqual(@as(usize, 5), fn_bc.code.len);
        try std.testing.expectEqual(op.push_bigint_i32, fn_bc.code[0]);
        try std.testing.expectEqual(case.expected, readI32(fn_bc.code, 1));
        try std.testing.expectEqual(@as(usize, 0), countOpcode(fn_bc.code, op.neg));
        try std.testing.expectEqual(@as(usize, 0), fn_bc.constants.values.len);
    }

    for ([_][]const u8{ "-(2147483648n)", "-(2147483649n)" }) |source| {
        var fn_bc = try parseExpr(&env, source);
        defer fn_bc.deinit(env.rt);

        try expectOpcodeSequence(fn_bc.code, &.{ op.push_const8, op.neg });
        try std.testing.expectEqual(@as(usize, 1), fn_bc.constants.values.len);
        const constant = fn_bc.constants.get(readConstIndexAtOpcode(fn_bc.code, 0)).?;
        try std.testing.expect(constant.isBigInt());
    }

    var positive_bigint = try parseExpr(&env, "1n");
    defer positive_bigint.deinit(env.rt);
    try std.testing.expectEqual(op.push_bigint_i32, positive_bigint.code[0]);
    try std.testing.expectEqual(@as(i32, 1), readI32(positive_bigint.code, 1));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(positive_bigint.code, op.neg));

    var negative_number = try parseExpr(&env, "-(1)");
    defer negative_number.deinit(env.rt);
    try expectOpcodeSequence(negative_number.code, &.{op.push_minus1});

    var negative_zero = try parseExpr(&env, "-(0)");
    defer negative_zero.deinit(env.rt);
    try expectOpcodeSequence(negative_zero.code, &.{ op.push_0, op.neg });
}

test "W5: folded parenthesized bigint keeps the unary minus source position" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var fn_bc = try parseExpr(&env,
        \\
        \\-(
        \\  1n
        \\)
    );
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.push_bigint_i32, fn_bc.code[0]);
    try std.testing.expectEqual(@as(i32, -1), readI32(fn_bc.code, 1));
    const source_loc = try engine.bytecode.pipeline.pc2line.findSourceLocation(fn_bc.fb.pc2lineBuf(), 0);
    try std.testing.expectEqual(@as(i32, 2), source_loc.line_num);
    try std.testing.expectEqual(@as(i32, 1), source_loc.col_num);
}

test "F4: regexp literal stores pattern then parse-time bytecode in the constant pool" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var parsed = try compileForTest(env.rt, "/a+/gi;", .{ .mode = .script, .filename = "regexp-literal.js" });
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
    const code = parsed.byteCode();
    const constants = parsed.constants();

    var previous_previous_pc: ?usize = null;
    var previous_pc: ?usize = null;
    var regexp_pc: ?usize = null;
    var pc: usize = 0;
    while (pc < code.len) {
        if (code[pc] == op.regexp) {
            regexp_pc = pc;
            break;
        }
        previous_previous_pc = previous_pc;
        previous_pc = pc;
        const opcode_size = engine.bytecode.opcode.sizeOf(code[pc]);
        try std.testing.expect(opcode_size != 0);
        pc += opcode_size;
    }

    try std.testing.expect(regexp_pc != null);
    try expectSemanticOpcodeAt(code, previous_previous_pc.?, op.push_const);
    try expectSemanticOpcodeAt(code, previous_pc.?, op.push_const);
    try std.testing.expectEqual(@as(usize, 0), countOpcode(code, op.push_atom_value));
    try std.testing.expectEqual(@as(usize, 2), constants.len);

    const pattern_index = readConstIndexAtOpcode(code, previous_previous_pc.?);
    const compiled_index = readConstIndexAtOpcode(code, previous_pc.?);
    try std.testing.expectEqual(@as(u32, 0), pattern_index);
    try std.testing.expectEqual(@as(u32, 1), compiled_index);

    const pattern_value = constants[pattern_index];
    const pattern_string = pattern_value.asStringBodyRaw() orelse return error.TestExpectedEqual;
    try std.testing.expect(pattern_string.eqlBytes("a+"));

    const compiled_value = constants[compiled_index];
    const compiled_string = compiled_value.asStringBodyRaw() orelse return error.TestExpectedEqual;
    try std.testing.expect(!compiled_string.isWide());

    var expected = try engine.libs.regexp.compilePatternAndFlags(std.testing.allocator, "a+", "gi");
    defer expected.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, expected.bytecode, compiled_string.borrowLatin1().?);
}

test "F4: regexp pattern constant decodes UTF-8 before the following constant" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var parsed = try compileForTest(env.rt, "print(/π+/u, 1.5);", .{
        .mode = .script,
        .filename = "regexp-unicode-cpool.js",
    });
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const code = parsed.byteCode();
    const constants = parsed.constants();
    try std.testing.expectEqual(@as(usize, 3), constants.len);

    var regexp_pc: ?usize = null;
    var previous_previous_pc: ?usize = null;
    var previous_pc: ?usize = null;
    var pc: usize = 0;
    while (pc < code.len) {
        if (code[pc] == op.regexp) {
            regexp_pc = pc;
            break;
        }
        previous_previous_pc = previous_pc;
        previous_pc = pc;
        const opcode_size = engine.bytecode.opcode.sizeOf(code[pc]);
        try std.testing.expect(opcode_size != 0);
        pc += opcode_size;
    }

    try std.testing.expect(regexp_pc != null);
    try expectSemanticOpcodeAt(code, previous_previous_pc.?, op.push_const);
    try expectSemanticOpcodeAt(code, previous_pc.?, op.push_const);
    try std.testing.expectEqual(@as(u32, 0), readConstIndexAtOpcode(code, previous_previous_pc.?));
    try std.testing.expectEqual(@as(u32, 1), readConstIndexAtOpcode(code, previous_pc.?));

    const pattern = constants[0].asStringBodyRaw() orelse return error.TestExpectedEqual;
    try std.testing.expect(pattern.isWide());
    try std.testing.expectEqualSlices(u16, &.{ 0x03c0, '+' }, pattern.utf16());

    var following_constant_pc: ?usize = null;
    pc = regexp_pc.? + engine.bytecode.opcode.sizeOf(op.regexp);
    while (pc < code.len) {
        if (code[pc] == op.push_const8 or code[pc] == op.push_const) {
            following_constant_pc = pc;
            break;
        }
        const opcode_size = engine.bytecode.opcode.sizeOf(code[pc]);
        try std.testing.expect(opcode_size != 0);
        pc += opcode_size;
    }
    try std.testing.expect(following_constant_pc != null);
    try std.testing.expectEqual(@as(u32, 2), readConstIndexAtOpcode(code, following_constant_pc.?));
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), constants[2].as(.float64).?, 0.0);
}

test "F4: invalid regexp releases its published pattern constant" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var parsed = try compileForTest(env.rt, "/(/;", .{
        .mode = .script,
        .filename = "invalid-regexp.js",
    });
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error != null);
    try std.testing.expectEqual(parser.CompilePath.syntax_error_guard, parsed.parse_path);
    try std.testing.expect(std.mem.indexOf(u8, parsed.syntax_error.?.message, "invalid regular expression") != null);
}

test "F4: boolean and null literals" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var t_bc = try parseExpr(&env, "true");
    defer t_bc.deinit(env.rt);
    try std.testing.expectEqualSlices(u8, &[_]u8{op.push_true}, t_bc.code);

    var f_bc = try parseExpr(&env, "false");
    defer f_bc.deinit(env.rt);
    try std.testing.expectEqualSlices(u8, &[_]u8{op.push_false}, f_bc.code);

    var n_bc = try parseExpr(&env, "null");
    defer n_bc.deinit(env.rt);
    try std.testing.expectEqualSlices(u8, &[_]u8{op.null}, n_bc.code);
}

test "F4: identifier reads global via get_var" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "x");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 3), fn_bc.code.len);
    try std.testing.expectEqual(op.get_var, fn_bc.code[0]);
    try std.testing.expectEqual(@as(u16, 0), readU16AtOpcode(fn_bc.code, 0));
    try std.testing.expectEqual(@as(usize, 0), fn_bc.atom_operands.len);
    try std.testing.expectEqual(@as(usize, 1), fn_bc.closure_var.len);
}

test "F4: parseExprBinary level 1 (mul/div/mod)" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "2 * 3");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_2, op.push_3, op.mul });
}

test "F4: parseExprBinary level 2 (add/sub) is left-associative" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "1 + 2 - 3");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_1, op.push_2, op.add, op.push_3, op.sub });
}

test "F4: precedence — multiplication before addition" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "1 + 2 * 3");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_1, op.push_2, op.push_3, op.mul, op.add });
}

test "F4: parentheses override precedence" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "(1 + 2) * 3");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_1, op.push_2, op.add, op.push_3, op.mul });
}

test "F4: binary precedence climbs through all eight levels" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "0 | 1 ^ 2 & 3 == 4 < 5 << 6 + 7 * 1");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{
        op.push_0, op.push_1, op.push_2, op.push_3, op.push_4, op.push_5, op.push_6, op.push_7, op.push_1,
        op.mul,    op.add,    op.shl,    op.lt,     op.eq,     op.@"and", op.xor,    op.@"or",
    });
}

test "F4: comparison operators map to op.lt/op.lte/op.eq/op.strict_eq" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var lt_bc = try parseExpr(&env, "1 < 2");
    defer lt_bc.deinit(env.rt);
    try std.testing.expectEqual(op.lt, lt_bc.code[lt_bc.code.len - 1]);

    var lte_bc = try parseExpr(&env, "1 <= 2");
    defer lte_bc.deinit(env.rt);
    try std.testing.expectEqual(op.lte, lte_bc.code[lte_bc.code.len - 1]);

    var eq_bc = try parseExpr(&env, "1 == 2");
    defer eq_bc.deinit(env.rt);
    try std.testing.expectEqual(op.eq, eq_bc.code[eq_bc.code.len - 1]);

    var seq_bc = try parseExpr(&env, "1 === 2");
    defer seq_bc.deinit(env.rt);
    try std.testing.expectEqual(op.strict_eq, seq_bc.code[seq_bc.code.len - 1]);
}

test "F4: null comparison lowering keeps strict folds and loose equality distinct" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var strict_null = try parseExpr(&env, "value === null");
    defer strict_null.deinit(env.rt);
    try expectOpcodeSequence(strict_null.code, &.{ op.get_var, op.is_null });

    var strict_undefined = try parseExpr(&env, "value === void 0");
    defer strict_undefined.deinit(env.rt);
    try expectOpcodeSequence(strict_undefined.code, &.{ op.get_var, op.ext0 });

    var strict_neq_condition = try parseStatement(&env, "if (value !== null) result;");
    defer strict_neq_condition.deinit(env.rt);
    try expectOpcodeSequence(strict_neq_condition.code, &.{
        op.get_var,
        op.is_null,
        op.if_true8,
        op.get_var,
        op.drop,
    });

    var loose_null = try parseExpr(&env, "value == null");
    defer loose_null.deinit(env.rt);
    try expectOpcodeSequence(loose_null.code, &.{ op.get_var, op.null, op.eq });
}

test "F4: bitwise levels 6/7/8 (and/xor/or) and shifts" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var and_bc = try parseExpr(&env, "1 & 2");
    defer and_bc.deinit(env.rt);
    try std.testing.expectEqual(op.@"and", and_bc.code[and_bc.code.len - 1]);

    var xor_bc = try parseExpr(&env, "1 ^ 2");
    defer xor_bc.deinit(env.rt);
    try std.testing.expectEqual(op.xor, xor_bc.code[xor_bc.code.len - 1]);

    var or_bc = try parseExpr(&env, "1 | 2");
    defer or_bc.deinit(env.rt);
    try std.testing.expectEqual(op.@"or", or_bc.code[or_bc.code.len - 1]);

    var shl_bc = try parseExpr(&env, "1 << 2");
    defer shl_bc.deinit(env.rt);
    try std.testing.expectEqual(op.shl, shl_bc.code[shl_bc.code.len - 1]);

    var shr_bc = try parseExpr(&env, "1 >>> 2");
    defer shr_bc.deinit(env.rt);
    try std.testing.expectEqual(op.shr, shr_bc.code[shr_bc.code.len - 1]);
}

test "F4: unary +/-/~/! lower to plus/neg/not/lnot" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var pos_bc = try parseExpr(&env, "+x");
    defer pos_bc.deinit(env.rt);
    try std.testing.expectEqual(op.to_number, pos_bc.code[pos_bc.code.len - 1]);

    var neg_bc = try parseExpr(&env, "-x");
    defer neg_bc.deinit(env.rt);
    try std.testing.expectEqual(op.neg, neg_bc.code[neg_bc.code.len - 1]);

    var not_bc = try parseExpr(&env, "~x");
    defer not_bc.deinit(env.rt);
    try std.testing.expectEqual(op.not, not_bc.code[not_bc.code.len - 1]);

    var lnot_bc = try parseExpr(&env, "!x");
    defer lnot_bc.deinit(env.rt);
    try std.testing.expectEqual(op.lnot, lnot_bc.code[lnot_bc.code.len - 1]);
}

test "F4: negation reverses a conditional branch and materializes a boolean in value context" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const cases = [_]struct { src: []const u8, hits: usize, branch: ?u8 = null }{
        .{ .src = "if (x) { y(); }", .hits = 0, .branch = op.if_false },
        .{ .src = "if (x !== 0) { y(); }", .hits = 0 },
        .{ .src = "while (x) { y(); }", .hits = 0 },
        .{ .src = "if (!x) { y(); }", .hits = 0, .branch = op.if_true },
        .{ .src = "while (!x) { y(); }", .hits = 0 },
        .{ .src = "for (; !x; ) { y(); }", .hits = 0 },
        .{ .src = "u = !x;", .hits = 1 },
        .{ .src = "u = !!x;", .hits = 2 },
    };
    for (cases) |c| {
        var bc = try parseStatement(&env, c.src);
        defer bc.deinit(env.rt);
        const hits = countOpcode(bc.code, op.lnot);
        if (c.branch) |branch| try std.testing.expectEqual(@as(usize, 1), countSemanticOpcode(bc.code, branch));
        std.testing.expectEqual(c.hits, hits) catch |err| {
            std.debug.print("lnot count mismatch for `{s}`: expected {d}, got {d}\n", .{ c.src, c.hits, hits });
            return err;
        };
    }
}

test "F4: typeof identifier uses get_var_undef + typeof" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "typeof x");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 4), fn_bc.code.len);
    try std.testing.expectEqual(op.get_var_undef, fn_bc.code[0]);
    try std.testing.expectEqual(@as(u16, 0), readU16AtOpcode(fn_bc.code, 0));
    try std.testing.expectEqual(op.typeof, fn_bc.code[3]);
}

test "F4: typeof optional chain parses full chain" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "typeof x?.y?.z");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.typeof, fn_bc.code[fn_bc.code.len - 1]);
}

test "F4: typeof comparisons select final short tests at the condition boundary" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var equality = try parseExpr(&env, "typeof x === \"undefined\"");
    defer equality.deinit(env.rt);
    try expectOpcodeSequence(equality.code, &.{ op.get_var_undef, op.ext0 });

    var inequality_condition = try parseStatement(&env, "if (typeof x !== \"function\") result;");
    defer inequality_condition.deinit(env.rt);
    try expectOpcodeSequence(inequality_condition.code, &.{
        op.get_var_undef,
        op.ext0,
        op.if_true8,
        op.get_var,
        op.drop,
    });
    const branch_pc =
        engine.bytecode.opcode.sizeOf(op.get_var_undef) +
        engine.bytecode.opcode.sizeOf(op.ext0);
    try std.testing.expectEqual(inequality_condition.code.len, readRelTarget32(inequality_condition.code, branch_pc));
}

test "F4: numeric discard in void keeps only undefined" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "void 0");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{op.undefined});
}

test "M3.1 F4: strict eval and arguments update targets are rejected" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    try std.testing.expectError(error.InvalidAssignmentTarget, parseExprStrict(&env, "++eval"));
    try std.testing.expectError(error.InvalidAssignmentTarget, parseExprStrict(&env, "arguments--"));
}

test "F4: power operator is right-associative" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "2 ** 3");
    defer fn_bc.deinit(env.rt);
    try std.testing.expectEqual(op.pow, fn_bc.code[fn_bc.code.len - 1]);
}

test "F4: logical && uses dup + if_false short-circuit" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "x && y");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dup, op.if_false8, op.drop, op.get_var });
    const target = readRelTarget32(fn_bc.code, 4);
    try std.testing.expectEqual(fn_bc.code.len, target);
}

test "F4: logical || uses dup + if_true short-circuit" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "x || y");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dup, op.if_true8, op.drop, op.get_var });
    const target = readRelTarget32(fn_bc.code, 4);
    try std.testing.expectEqual(fn_bc.code.len, target);
}

test "F4: if consumes three-term logical chains with final branch snapshots" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var and_bc = try parseStatement(&env, "if (a && b && c) result;");
    defer and_bc.deinit(env.rt);
    try expectOpcodeSequence(and_bc.code, &.{
        op.get_var,
        op.if_false8,
        op.get_var,
        op.if_false8,
        op.get_var,
        op.if_false8,
        op.get_var,
        op.drop,
    });
    try std.testing.expectEqual(and_bc.code.len, readRelTarget32(and_bc.code, 3));
    try std.testing.expectEqual(and_bc.code.len, readRelTarget32(and_bc.code, 8));
    try std.testing.expectEqual(and_bc.code.len, readRelTarget32(and_bc.code, 13));

    var or_bc = try parseStatement(&env, "if (a || b || c) result;");
    defer or_bc.deinit(env.rt);
    try expectOpcodeSequence(or_bc.code, &.{
        op.get_var,
        op.dup,
        op.if_true8,
        op.drop,
        op.get_var,
        op.dup,
        op.if_true8,
        op.drop,
        op.get_var,
        op.if_false8,
        op.get_var,
        op.drop,
    });
    try std.testing.expectEqual(@as(usize, 17), readRelTarget32(or_bc.code, 4));
    try std.testing.expectEqual(@as(usize, 17), readRelTarget32(or_bc.code, 11));
    try std.testing.expectEqual(or_bc.code.len, readRelTarget32(or_bc.code, 17));
}

test "F4: logical producer uses one source-less shared merge label" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const fixtures = [_]struct {
        source: []const u8,
        branch_op: u8,
    }{
        .{ .source = "a && b && c", .branch_op = op.if_false },
        .{ .source = "a || b || c", .branch_op = op.if_true },
    };

    for (fixtures) |fixture| {
        const name = try env.rt.internAtom("runtime-expression");
        var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, fixture.source);
        var state = try ParseState.initWithRuntime(env.rt, &lex, name);
        defer state.deinit(env.rt);
        try parser_core.parseExpr(&state);

        const b = state.function_def.builder.?;
        const code = b.code[0..b.code_len];

        var branch_label: ?u32 = null;
        var branch_count: usize = 0;
        var synthetic_count: usize = 0;
        var pc: usize = 0;
        while (pc < code.len) {
            const opcode_id = code[pc];
            const size: usize = @intCast(engine.bytecode.opcode.sizeOfPhase1(opcode_id));
            try std.testing.expect(size != 0 and pc + size <= code.len);

            const is_synthetic = opcode_id == op.dup or
                opcode_id == fixture.branch_op or
                opcode_id == op.drop;
            if (is_synthetic) {
                synthetic_count += 1;
                for (b.source_slots[0..b.source_len]) |slot| {
                    try std.testing.expect(slot.temp_offset != @as(u32, @intCast(pc)));
                }
            }

            if (opcode_id == fixture.branch_op) {
                // A jump's 4-byte operand carries the LabelId it relocates to.
                const target = readU32(code, pc + 1);
                if (branch_label) |expected_label| {
                    try std.testing.expectEqual(expected_label, target);
                } else {
                    branch_label = target;
                }
                branch_count += 1;
            }
            pc += size;
        }

        try std.testing.expectEqual(@as(usize, 2), branch_count);
        // Six synthetic ops (dup/branch/drop per operand pair), and both
        // branches share ONE merge label -- which the producer left unbound
        // until the consumer of the logical expression binds it.
        try std.testing.expectEqual(@as(usize, 6), synthetic_count);
        const label_index = branch_label orelse return error.TestExpectedEqual;
        try std.testing.expect(label_index < b.label_len);
        var referencing: usize = 0;
        for (b.relocs[0..b.reloc_len]) |reloc| {
            const operand = readU32(code, reloc.operand_offset);
            if (operand == label_index) referencing += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), referencing);
    }
}

test "F4: collapsed multiline logical branches retain source progression" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var function = try parseStatement(&env,
        \\if (a &&
        \\    b &&
        \\    c) result;
    );
    defer function.deinit(env.rt);

    const expected_sources = [_]struct {
        line_num: i32,
        col_num: i32,
    }{
        // QuickJS does not attach source events to the synthetic logical
        // branches.  Each branch therefore inherits the identifier source
        // event for a/b/c.
        .{ .line_num = 1, .col_num = 5 },
        .{ .line_num = 2, .col_num = 5 },
        .{ .line_num = 3, .col_num = 5 },
    };
    var branch_count: usize = 0;
    var pc: usize = 0;
    while (pc < function.code.len) {
        const opcode_id = function.code[pc];
        const size: usize = @intCast(engine.bytecode.opcode.sizeOf(opcode_id));
        try std.testing.expect(size != 0 and pc + size <= function.code.len);
        if (opcode_id == op.if_false8) {
            try std.testing.expect(branch_count < expected_sources.len);
            const source_loc = try engine.bytecode.pipeline.pc2line.findSourceLocation(
                function.fb.pc2lineBuf(),
                @intCast(pc),
            );
            try std.testing.expectEqual(expected_sources[branch_count].line_num, source_loc.line_num);
            try std.testing.expectEqual(expected_sources[branch_count].col_num, source_loc.col_num);
            branch_count += 1;
        }
        pc += size;
    }
    try std.testing.expectEqual(expected_sources.len, branch_count);
}

test "F4: nullish coalescing ?? uses is_undefined_or_null gate" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "x ?? y");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dup, op.is_undefined_or_null, op.if_false8, op.drop, op.get_var });
    const target = readRelTarget32(fn_bc.code, 5);
    try std.testing.expectEqual(fn_bc.code.len, target);
}

test "M3.1 F4: nullish coalescing chains and rejects direct logical mixing" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "x ?? y ?? z");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 2), countOpcode(fn_bc.code, op.is_undefined_or_null));
    try expectParseStatementError(&env, "var r = x || y ?? z;");
    try expectParseStatementError(&env, "var r = x && y ?? z;");
    try expectParseStatementError(&env, "var r = x ?? y || z;");
    try expectParseStatementError(&env, "var r = x ?? y && z;");
}

test "F4: discarded short-circuit with assignment RHS keeps function stack balanced" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const failing_cases = [_][]const u8{
        "function f(p){ p ?? (p = 5); }",
        "function f(p){ p || (p = 5); }",
        "function f(p){ p && (p = 5); }",
        "const f = (p) => { p ?? (p = 5); };",
    };
    for (failing_cases) |source| {
        var fn_bc = try parseStatementWithTopLevelChildren(&env, source);
        defer fn_bc.deinit(env.rt);
    }

    const control_cases = [_][]const u8{
        "function f(p){ let x = p ?? 5; return x; }",
        "function f(p){ p ?? 5; }",
        "pos ?? (pos = 5);",
    };
    for (control_cases) |source| {
        var fn_bc = try parseStatement(&env, source);
        defer fn_bc.deinit(env.rt);
    }
}

test "F4: discarded conditional assignment arms keep function stack balanced" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const cases = [_][]const u8{
        "function f(){ a ? b = 1 : c; }",
        "function f(){ a ? b : c = 1; }",
        "function f(){ c ? 0 : p = 1; }",
        "function f(){ a ? b : c -= 1; }",
        "function f(){ a ? b : c[d] = b; }",
    };
    for (cases) |source| {
        var fn_bc = try parseStatementWithTopLevelChildren(&env, source);
        defer fn_bc.deinit(env.rt);
    }
}

test "F4: ternary cond ? a : b folds the fragment exit goto to its terminator" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a ? b : c");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.if_false8, op.get_var, op.return_undef, op.get_var });
    const else_target = readRelTarget32(fn_bc.code, 3);
    try std.testing.expectEqual(@as(usize, 9), else_target);
}

test "F4: simple assignment x = 1 emits push ; dup ; put_var (KEEP_TOP)" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "x = 1");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_1, op.dup, op.put_var });
}

test "F4: function-local assignment result reaches dup put to set fold" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(
        &env,
        "function f() { var x; return x = 1; }",
    );
    defer fn_bc.deinit(env.rt);

    const child = findFunctionConstantNamed(&fn_bc, env.rt, "f") orelse return error.TestExpectedEqual;
    try expectOpcodeSequence(child.byteCode(), &.{ op.push_1, op.set_loc0, op.@"return" });
}

test "F4: compound assignment x += 1 emits get_var ; rhs ; add ; dup ; put_var" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "x += 1");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.push_1, op.add, op.dup, op.put_var });
}

test "F4: numeric discard in comma removes pure left and keeps right" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "1, 2");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{op.push_2});
}

test "F4: member access a.b emits get_var_field + get_field" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a.b");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var_field, op.get_field });
}

test "F4: index access a[i] emits get_var ; get_var ; get_array_el" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a[i]");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.get_array_el });
}

// ---- F4 slice 2 -----------------------------------------------------

test "F4: nested assignment 1 + (a = b) preserves the leading push" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "1 + (a = b)");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_1, op.get_var, op.dup, op.put_var, op.add });
}

test "F4: string literal lowers to push_atom_value" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "\"hello\"");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 5), fn_bc.code.len);
    try std.testing.expectEqual(op.push_atom_value, fn_bc.code[0]);
    try std.testing.expectEqual(@as(usize, 1), fn_bc.atom_operands.len);
}

test "F4: empty string literal lowers to push_empty_string" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "\"\"");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 1), fn_bc.code.len);
    try std.testing.expectEqual(op.push_empty_string, fn_bc.code[0]);
}

test "F4: array literal lowers to push elements ; array_from N" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "[1, 2, 3]");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_1, op.push_2, op.push_3, op.array_from });
    const argc = readU16AtOpcode(fn_bc.code, 3);
    try std.testing.expectEqual(@as(u16, 3), argc);
}

test "F4: empty array literal emits array_from 0" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "[]");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 3), fn_bc.code.len);
    try std.testing.expectEqual(op.array_from, fn_bc.code[0]);
    const argc = std.mem.readInt(u16, fn_bc.code[1..3], .little);
    try std.testing.expectEqual(@as(u16, 0), argc);
}

test "F4: trailing comma in array literal is allowed" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "[1, 2,]");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_1, op.push_2, op.array_from });
    const argc = readU16AtOpcode(fn_bc.code, 2);
    try std.testing.expectEqual(@as(u16, 2), argc);
}

test "F4: two-slot object literal carries its allocation capacity hint" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ a: 1, b: 2 }");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.object_slots4, op.push_1, op.define_field, op.push_2, op.define_field });
}

test "F4: object literal capacity hint counts unique static slots only" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const hinted = [_][]const u8{
        "{ a: 1 }",
        "{ a: 1, a: 2 }",
        "{ __proto__: null, a: 1, b: 2 }",
        "{ get x() {}, set x(v) {} }",
        "{ a: 1, b: 2, c: 3 }",
        "{ a: 1, b: 2, c: 3, d: 4 }",
        "{ a: 1, b: 2, a: 3, c: 4, d: 5 }",
        "{ a: 1, b: 2, c() {}, get d() {} }",
    };
    for (hinted) |source| {
        var fn_bc = try parseExpr(&env, source);
        defer fn_bc.deinit(env.rt);
        try std.testing.expectEqual(op.object_slots4, fn_bc.code[0]);
    }

    const hinted_wide = [_][]const u8{
        "{ a: 1, b: 2, c: 3, d: 4, e: 5 }",
        "{ a: 1, b: 2, c: 3, d: 4, e: 5, f: 6, g: 7, h: 8 }",
        "{ a: 1, b: 2, a: 3, c: 4, d: 5, e: 6, e: 7 }",
        "{ a: 1, b: 2, c() {}, get d() {}, set d(v) {}, e: 5 }",
    };
    for (hinted_wide) |source| {
        var fn_bc = try parseExpr(&env, source);
        defer fn_bc.deinit(env.rt);
        try std.testing.expectEqual(op.object_slots8, fn_bc.code[0]);
    }

    const unhinted = [_][]const u8{
        "{}",
        "{ __proto__: null }",
        "{ a: 1, b: 2, c: 3, d: 4, e: 5, f: 6, g: 7, h: 8, i: 9 }",
        "{ [x]: 1 }",
        "{ a: 1, ...x }",
        "{ a: 1, b: 2, c: 3, ...x }",
    };
    for (unhinted) |source| {
        var fn_bc = try parseExpr(&env, source);
        defer fn_bc.deinit(env.rt);
        try std.testing.expectEqual(op.object, fn_bc.code[0]);
    }
}

test "F4: empty object literal emits object" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{}");
    defer fn_bc.deinit(env.rt);

    // Note: a leading `{` at expression position is ambiguous with a
    // block statement; in expression context our parser treats it as an
    // object literal. F5 will resolve the statement-level ambiguity.
    try std.testing.expectEqual(@as(usize, 1), fn_bc.code.len);
    try std.testing.expectEqual(op.object, fn_bc.code[0]);
}

test "F4: shorthand object property { x } emits get_var x ; define_field x" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ x }");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.object_slots4, op.get_var, op.define_field });
}

test "M3.1 F4: computed object property emits define_array_el" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ [\"x\"]: 1 }");
    defer fn_bc.deinit(env.rt);

    // The final property-value cleanup is also the discarded expression
    // result, so the final-bytecode drop; return_undef fold removes it.
    // C0: to_propkey's final encoding is the carrier pair.
    try expectOpcodeSequence(fn_bc.code, &.{
        op.object,
        op.push_atom_value,
        op.ext0,
        op.push_1,
        op.define_array_el,
    });
    try std.testing.expectEqual(@as(usize, 1), countSubOpcode(fn_bc.code, engine.bytecode.opcode.ext0_sub.to_propkey));
}

test "M3.1 F4: object spread emits copy_data_properties" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ a: 1, ...b }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.object, fn_bc.code[0]);
    try std.testing.expect(std.mem.indexOfScalar(u8, fn_bc.code, op.copy_data_properties) != null);
}

test "M3.1 F4: keyword object property names parse as literal keys" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ default: 1, while: 2 }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.object_slots4, fn_bc.code[0]);
    try std.testing.expectEqual(@as(usize, 2), countOpcode(fn_bc.code, op.define_field));
}

test "M3.1 F4: object literal __proto__ emits set_proto" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ \"__proto__\": null }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.object, fn_bc.code[0]);
    try std.testing.expect(countSubOpcode(fn_bc.code, engine.bytecode.opcode.ext0_sub.set_proto) > 0);
}

test "M3.1 F4: object method shorthand emits define_method" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExprWithTopLevelChildren(&env, "{ default() { return 1; } }");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    // QuickJS leaves object method bytecode unnamed; OP_define_method assigns
    // the function object's visible name from the property key at runtime.
    try expectAtomName(&env, child.func_name, "");
    try std.testing.expectEqual(op.object_slots4, fn_bc.code[0]);
    try std.testing.expect(std.mem.indexOfScalar(u8, fn_bc.code, op.define_method) != null);
}

test "M3.1 F4: for-await close keeps body statement source location" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const source =
        \\async function f() {
        \\  const iter = {
        \\    i: 0,
        \\    [Symbol.asyncIterator]() { return this; },
        \\    next() { return Promise.resolve({ value: 1, done: false }); },
        \\    return() { return Promise.reject(new Error("boom")); },
        \\  };
        \\  try {
        \\    for await (const value of iter) {
        \\      void value;
        \\      break;
        \\    }
        \\  } catch (err) {
        \\  }
        \\}
    ;

    var fn_bc = try parseStatementWithTopLevelChildren(&env, source);
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    var iterator_close_pc: ?usize = null;
    var pc: usize = 0;
    while (pc < child.byteCode().len) {
        const op_id = child.byteCode()[pc];
        if (op_id == op.iterator_check_object) {
            iterator_close_pc = pc;
            break;
        }
        const size = engine.bytecode.opcode.sizeOf(op_id);
        if (size == 0) return error.TestExpectedEqual;
        pc += size;
    }
    const close_pc = iterator_close_pc orelse return error.TestExpectedEqual;

    const decoded = try engine.bytecode.pipeline.pc2line.decode(std.testing.allocator, .{
        .bytes = child.pc2lineBuf(),
        .memory = env.rt.nativeAllocator(),
    });
    defer std.testing.allocator.free(decoded);

    const start = child.startLocation();
    var line_num = start.line_num;
    var col_num = start.col_num;
    for (decoded) |slot| {
        if (slot.pc > close_pc) break;
        line_num = slot.line_num;
        col_num = slot.col_num;
    }
    try std.testing.expectEqual(@as(i32, 10), line_num);
    // The synthetic AsyncIteratorClose emits no source event, so a rejected
    // return() result reports the last body-expression event, the `value`
    // identifier in `void value`.
    try std.testing.expectEqual(@as(i32, 12), col_num);
}

test "M3.1 F4: the program root's scope marker and source authority are stream events" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "x;");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureScriptRoot(&state);
    try state.beginProgramEmission();

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    // qjs push_scope emits the body-scope marker as the program's first
    // instruction; the source authority is a marker beside the stream rather
    // than the legacy `line_num` temp opcode inside it.
    const b = state.function_def.builder.?;
    try std.testing.expectEqual(op.enter_scope, b.code[0]);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, b.code[1..3], .little));
    try std.testing.expect(b.source_len > 0);
    try std.testing.expectEqual(@as(i32, 1), b.source_slots[0].line);

    try state.emitReturnUndefined();
    var lowered = try Lowered.finalize(&env, &state, .body);
    defer lowered.deinit(env.rt);
    try std.testing.expect(std.mem.indexOfScalar(u8, lowered.code, op.line_num) == null);
}

test "M3.1 F4: computed object method emits define_method_computed" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ [\"m\"]() { return 1; } }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.object, fn_bc.code[0]);
    try std.testing.expect(std.mem.indexOfScalar(u8, fn_bc.code, op.define_method_computed) != null);
}

test "M3.1 F4: object string getter emits define_method getter flag" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ get \"default\"() { return 1; } }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.object_slots4, fn_bc.code[0]);
    const offset = std.mem.indexOfScalar(u8, fn_bc.code, op.define_method) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u8, 5), fn_bc.code[offset + 5]);
}

test "M3.1 F4: object numeric setter emits define_method setter flag" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ set 0(v) { x = v; } }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.object_slots4, fn_bc.code[0]);
    const offset = std.mem.indexOfScalar(u8, fn_bc.code, op.define_method) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u8, 6), fn_bc.code[offset + 5]);
}

test "M3.1 F4: computed object getter emits define_method_computed getter flag" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ get [\"x\"]() { return 1; } }");
    defer fn_bc.deinit(env.rt);

    const offset = std.mem.indexOfScalar(u8, fn_bc.code, op.define_method_computed) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u8, 5), fn_bc.code[offset + 1]);
}

test "M3.1 F4: computed object keys emit to_propkey before definition" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ [key]: value }");
    defer fn_bc.deinit(env.rt);

    const key_offset = subOpcodeOffset(fn_bc.code, engine.bytecode.opcode.ext0_sub.to_propkey) orelse return error.TestExpectedEqual;
    const define_offset = std.mem.indexOfScalar(u8, fn_bc.code, op.define_array_el) orelse return error.TestExpectedEqual;
    try std.testing.expect(key_offset < define_offset);
}

test "M3.1 F4: duplicate non-computed __proto__ data fields reject" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    try std.testing.expectError(error.UnexpectedToken, parseExpr(&env, "{ __proto__: null, \"__proto__\": null }"));
}

test "M3.1 F4: computed __proto__ duplicate is permitted" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ __proto__: null, [\"__proto__\"]: 1 }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expect(countSubOpcode(fn_bc.code, engine.bytecode.opcode.ext0_sub.set_proto) > 0);
    try std.testing.expect(std.mem.indexOfScalar(u8, fn_bc.code, op.define_array_el) != null);
}

test "M3.1 F4: computed object key accepts logical and assignment" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ [x &&= 1]: 2 }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expect(hasAnyOpcode(fn_bc.code, &.{ op.if_false, op.if_false8 }));
    try std.testing.expect(std.mem.indexOfScalar(u8, fn_bc.code, op.define_array_el) != null);
}

test "M3.1 F4: computed object key accepts logical or assignment" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ [x ||= 1]: 2 }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expect(hasAnyOpcode(fn_bc.code, &.{ op.if_true, op.if_true8 }));
    try std.testing.expect(std.mem.indexOfScalar(u8, fn_bc.code, op.define_array_el) != null);
}

test "M3.1 F4: computed object key accepts indexed logical assignment" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ [a[0] ||= 1]: 2 }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expect(std.mem.indexOfScalar(u8, fn_bc.code, op.get_array_el3) != null);
    try std.testing.expect(hasAnyOpcode(fn_bc.code, &.{ op.if_true, op.if_true8 }));
    try std.testing.expect(std.mem.indexOfScalar(u8, fn_bc.code, op.define_array_el) != null);
}

test "M3.1 F4: computed object key accepts nullish assignment" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ [x ??= 1]: 2 }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expect(std.mem.indexOfScalar(u8, fn_bc.code, op.is_undefined_or_null) != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, fn_bc.code, op.define_array_el) != null);
}

test "F4: simple call f(a, b) emits get_var ; args ; call argc" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "f(a, b)");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.get_var, op.call2 });
}

test "F4: zero-arg call f() emits call 0" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "f()");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.call0 });
}

test "F4: method call obj.m(x) uses get_field2 + call_method" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "obj.m(x)");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_field2, op.get_var, op.call_method });
    // W1: `get_field2` grew one byte (cache_idx), so the trailing operands shift.
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, 12));
}

test "F4: get_length final fold consumes the ordinary length atom operand" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a.length");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_length });
    try std.testing.expectEqual(@as(usize, 0), fn_bc.atom_operands.len);
}

test "F4: length call consumer preserves get_field2 and its atom operand" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a.length()");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_field2_call_method, op.call_method });
    try std.testing.expectEqual(core.atom.ids.length.raw(), readU32(fn_bc.code, 4));
    try std.testing.expectEqual(@as(u16, 0), readU16AtOpcode(fn_bc.code, 9));
    try std.testing.expectEqualSlices(core.Atom, &.{core.atom.ids.length}, fn_bc.atom_operands);
}

test "F4: indexed call obj[k](x) uses get_array_el2 + call_method" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "obj[k](x)");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.get_array_el2, op.get_var, op.call_method });
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, 10));
}

test "F4: new X(a) emits get_var X ; dup ; get_var a ; call_constructor 1" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "new X(a)");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dup, op.get_var, op.call_constructor });
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, 7));
}

test "F4: bare new X (no args) emits call_constructor 0" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "new X");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dup, op.call_constructor });
    try std.testing.expectEqual(@as(u16, 0), readU16AtOpcode(fn_bc.code, 4));
}

test "F4: postfix x++ emits get_var ; post_inc ; put_var" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "x++");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.post_inc, op.put_var });
}

test "F4: postfix x-- emits get_var ; post_dec ; put_var" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "x--");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.post_dec, op.put_var });
}

test "F4: prefix ++x emits get_var ; inc ; dup ; put_var" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "++x");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.inc, op.dup, op.put_var });
}

test "F4: prefix --x emits get_var ; dec ; dup ; put_var" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "--x");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dec, op.dup, op.put_var });
}

test "F4: delete unresolvable identifier emits delete_var" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "delete x");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 5), fn_bc.code.len);
    try std.testing.expectEqual(op.delete_var, fn_bc.code[0]);
}

test "F4: delete a.b emits get_var a ; push_atom_value b ; delete" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "delete a.b");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.push_atom_value, op.delete });
}

test "F4: delete of a private field is rejected after ordinary-field transport" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    try std.testing.expectError(
        error.UnexpectedToken,
        parseExpr(&env, "class { #x; m() { return delete this.#x; } }"),
    );
}

test "F4: delete a.b.length rewrites optimized length load" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "delete a.b.length");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var_field, op.get_field, op.push_atom_value, op.delete });
}

test "F4: delete a[i] emits get_var a ; get_var i ; delete" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "delete a[i]");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.delete });
}

test "F4: delete on a non-reference yields drop ; push_true" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "delete (1 + 2)");
    defer fn_bc.deinit(env.rt);

    // ...add(1,2) ; drop ; push_true
    try std.testing.expectEqual(op.drop, fn_bc.code[fn_bc.code.len - 2]);
    try std.testing.expectEqual(op.push_true, fn_bc.code[fn_bc.code.len - 1]);
}

test "F4: chained call f(a)(b) emits two call ops" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "f(a)(b)");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.call1, op.get_var, op.call1 });
}

// ---- F4 slice 3: member-target assign + update ----------------------

test "F4: dotted assignment a.b = v emits get_var ; rhs ; insert2 ; put_field" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a.b = v");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.insert2, op.put_field });
}

test "F4: indexed assignment a[i] = v emits get_var ; key ; rhs ; insert3 ; put_array_el" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a[i] = v");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.get_var, op.insert3, op.put_array_el });
}

test "F4: compound dotted assignment a.b += v rewrites get_field to get_field2" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a.b += v");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_field2, op.get_var, op.add, op.insert2, op.put_field });
}

test "F4: compound indexed assignment a[i] += v keeps QuickJS indexed lvalue shape" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a[i] += v");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.get_array_el3, op.get_var, op.add, op.insert3, op.put_array_el });
}

test "F4: postfix dotted a.b++ emits get_field2 ; post_inc ; perm3 ; put_field" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a.b++");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_field2, op.post_inc, op.perm3, op.put_field });
}

test "F4: postfix indexed a[i]-- emits QuickJS indexed lvalue read ; post_dec ; perm4 ; put_array_el" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a[i]--");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.get_array_el3, op.post_dec, op.perm4, op.put_array_el });
}

test "F4: prefix ++a.b emits get_field2 ; inc ; insert2 ; put_field" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "++a.b");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_field2, op.inc, op.insert2, op.put_field });
}

test "F4: prefix --a[i] emits QuickJS indexed lvalue read ; dec ; insert3 ; put_array_el" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "--a[i]");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.get_array_el3, op.dec, op.insert3, op.put_array_el });
}

test "F4: final bytecode applies QuickJS discarded lvalue and loop update peepholes" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(
        &env,
        "function f(a, i) { var x = 0; for (; x < a.length; x++) { a.b++; a[i]--; a.b = x; a[i] = x; } return x; }",
    );
    defer fn_bc.deinit(env.rt);

    const child = findFunctionConstantNamed(&fn_bc, env.rt, "f") orelse return error.TestExpectedEqual;
    const code = child.byteCode();
    try std.testing.expectEqual(@as(usize, 1), countOpcode(code, op.get_length));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(code, op.inc_loc));
    try std.testing.expectEqual(@as(usize, 2), countOpcode(code, op.put_field));
    try std.testing.expectEqual(@as(usize, 2), countOpcode(code, op.put_array_el));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(code, op.insert2));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(code, op.insert3));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(code, op.perm3));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(code, op.perm4));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(code, op.post_inc));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(code, op.post_dec));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(code, op.drop));
}

test "F5: local x++ and --x reach the canonical final inc_loc snapshots" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const cases = [_]struct {
        source: []const u8,
        expected_op: u8,
    }{
        .{ .source = "function f() { var x; x++; }", .expected_op = op.inc_loc },
        .{ .source = "function f() { var x; --x; }", .expected_op = op.dec_loc },
    };
    for (cases) |case| {
        var root = try parseStatementWithTopLevelChildren(&env, case.source);
        defer root.deinit(env.rt);
        const child = findFunctionConstantNamed(&root, env.rt, "f") orelse return error.TestExpectedEqual;
        try std.testing.expectEqualSlices(u8, &.{ case.expected_op, 0, op.return_undef }, child.byteCode());
    }
}

test "F4: dotted assign value remains on stack via insert2 (chained)" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    // (a.b = v) + 1 — verifies the assignment leaves v on the stack.
    var fn_bc = try parseExpr(&env, "(a.b = v) + 1");
    defer fn_bc.deinit(env.rt);

    // Trailing add must follow put_field.
    try std.testing.expectEqual(op.add, fn_bc.code[fn_bc.code.len - 1]);
}

// ---- F4 slice 4: array holes + multi-level delete + optional chaining

test "F4: array hole [1, , 3] emits sparse define_field for present elements" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "[1, , 3]");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_1, op.array_from, op.push_3, op.define_field, op.dup, op.push_3, op.put_field });
    const argc = readU16AtOpcode(fn_bc.code, 1);
    try std.testing.expectEqual(@as(u16, 1), argc);
}

test "F4: leading hole [, 1] emits sparse define_field at index 1" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "[, 1]");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.array_from, op.push_1, op.define_field, op.dup, op.push_2, op.put_field });
    const argc = readU16AtOpcode(fn_bc.code, 0);
    try std.testing.expectEqual(@as(u16, 0), argc);
}

test "F4: consecutive holes [, , 1] emits sparse define_field at index 2" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "[, , 1]");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.array_from, op.push_1, op.define_field, op.dup, op.push_3, op.put_field });
    const argc = readU16AtOpcode(fn_bc.code, 0);
    try std.testing.expectEqual(@as(u16, 0), argc);
}

test "F4: multi-level delete a.b.c rewrites only the last get_field" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "delete a.b.c");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var_field, op.get_field, op.push_atom_value, op.delete });
}

test "F4: multi-level delete a.b[i] truncates the trailing get_array_el" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "delete a.b[i]");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var_field, op.get_field, op.get_var, op.delete });
}

test "F4: delete on a postfix update result evaluates and returns true" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "delete (a.b++)");
    defer fn_bc.deinit(env.rt);

    // The delete classifier still emits discard + true for the non-reference
    // result. resolve_labels then applies QuickJS's
    // `post_inc; perm3; put_field; drop -> inc; put_field` fold.
    try expectOpcodeSequence(fn_bc.code, &.{
        op.get_var,
        op.get_field2,
        op.inc,
        op.put_field,
        op.push_true,
    });
}

test "F4: optional chain a?.b emits inline chain_test + normal get_field" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a?.b");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dup, op.is_undefined_or_null, op.if_false8, op.drop, op.undefined, op.return_undef, op.get_field });
    const next_target = readRelTarget32(fn_bc.code, 5);
    try std.testing.expectEqual(@as(usize, 10), next_target);
}

test "F4: optional length value reaches the get_length final fold" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a?.length");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{
        op.get_var,
        op.dup,
        op.is_undefined_or_null,
        op.if_false8,
        op.drop,
        op.undefined,
        op.return_undef,
        op.get_length,
    });
    try std.testing.expectEqual(@as(usize, 10), readRelTarget32(fn_bc.code, 5));
    try std.testing.expectEqual(@as(usize, 11), fn_bc.code.len);
    try std.testing.expectEqual(@as(usize, 0), fn_bc.atom_operands.len);
}

test "F4: optional length call consumer preserves get_field2 and its atom operand" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a?.length()");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{
        op.get_var,
        op.dup,
        op.is_undefined_or_null,
        op.if_false8,
        op.drop,
        op.undefined,
        op.return_undef,
        op.get_field2_call_method,
        op.call_method,
    });
    try std.testing.expectEqual(@as(usize, 10), readRelTarget32(fn_bc.code, 5));
    try std.testing.expectEqual(@as(usize, 19), fn_bc.code.len);
    try std.testing.expectEqual(core.atom.ids.length.raw(), readU32(fn_bc.code, 11));
    try std.testing.expectEqual(@as(u16, 0), readU16AtOpcode(fn_bc.code, 16));
    try std.testing.expectEqualSlices(core.Atom, &.{core.atom.ids.length}, fn_bc.atom_operands);
}

test "F4: optional chain a?.[i] emits inline chain_test + get_array_el" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a?.[i]");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dup, op.is_undefined_or_null, op.if_false8, op.drop, op.undefined, op.return_undef, op.get_var, op.get_array_el });
}

test "F4: optional chain a?.b.c — chain test only at the ?. site" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a?.b.c");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dup, op.is_undefined_or_null, op.if_false8, op.drop, op.undefined, op.return_undef, op.get_field, op.get_field });
}

test "F4: a?.b?.c emits two chain_tests sharing a common chain exit" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a?.b?.c");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{
        op.get_var,   op.dup, op.is_undefined_or_null, op.if_false8, op.drop, op.undefined, op.return_undef,
        op.get_field, op.dup, op.is_undefined_or_null, op.if_false8, op.drop, op.undefined, op.return_undef,
        op.get_field,
    });
}

test "F4: optional call a?.() emits chain_test + plain call" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "a?.()");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dup, op.is_undefined_or_null, op.if_false8, op.drop, op.undefined, op.return_undef, op.call0 });
}

test "F4: method-on-opt-chain obj?.b(x) uses get_field2 + call_method" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "obj?.b(x)");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dup, op.is_undefined_or_null, op.if_false8, op.drop, op.undefined, op.return_undef, op.get_field2, op.get_var, op.call_method });
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, 19));
}

test "F4: parenthesized optional member call preserves receiver" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "(obj?.b)()");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{
        op.get_var,
        op.dup,
        op.is_undefined_or_null,
        op.if_false8,
        op.drop,
        op.undefined,
        op.goto8,
        op.get_field2,
        // QJS's closed-chain method bridge skips the short-circuit-only
        // receiver slot on the successful getter path.
        op.goto8,
        op.undefined,
        op.call_method,
    });
    try std.testing.expectEqual(@as(u16, 0), readU16AtOpcode(fn_bc.code, fn_bc.code.len - 3));
}

test "F4: optional call after parenthesized optional member keeps balanced exits" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "(obj?.b)?.()");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{
        op.get_var,
        op.dup,
        op.is_undefined_or_null,
        op.if_false8,
        op.drop,
        op.undefined,
        op.goto8,
        op.get_field2,
        op.goto8,
        op.undefined,
        op.dup,
        op.is_undefined_or_null,
        op.if_false8,
        op.drop,
        op.drop,
        op.undefined,
        op.return_undef,
        op.call_method,
    });
    try std.testing.expectEqual(@as(u16, 0), readU16AtOpcode(fn_bc.code, fn_bc.code.len - 3));
}

test "F4: optional chain accepts keyword property names" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const cases = [_][]const u8{
        "x.issues[i]?.continue !== true",
        "obj?.delete",
        "obj?.catch()",
    };
    for (cases) |source| {
        var fn_bc = try parseExpr(&env, source);
        defer fn_bc.deinit(env.rt);
        try std.testing.expect(fn_bc.code.len > 0);
    }
}

test "F4: indexed-call-on-opt-chain obj?.[k](x) uses get_array_el2 + call_method" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "obj?.[k](x)");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dup, op.is_undefined_or_null, op.if_false8, op.drop, op.undefined, op.return_undef, op.get_var, op.get_array_el2, op.get_var, op.call_method });
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, 17));
}

// ---- F4 finish: tagged templates -----------------------------------

test "F4: tagged template tag`hello` emits singleton template-object + call 1" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "tag`hello`");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.push_atom_value, op.array_from, op.push_atom_value, op.array_from, op.define_field, op.call1 });
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, 8));
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, 16));
}

test "F4: tagged template tag`a${x}b` includes substitutions in argc" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "tag`a${x}b`");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.undefined, op.get_var, op.call2 });
}

test "F4: tagged template on member access obj.tag`hello` rewrites to call_method" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "obj.tag`hello`");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_field2, op.push_atom_value, op.array_from, op.push_atom_value, op.array_from, op.define_field, op.call_method });
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, 14));
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, 22));
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, 30));
}

test "prop-site cache: every final field instruction carries a cache_idx and the function owns one slot per site" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    // get_field (o.a), put_field (o.b = ...), get_field2 (o.m()), and the
    // emit-time fusions get_loc0_field / get_field_field2 all carry one
    // property site each, numbered in emission order.
    var fn_bc = try parseExprWithTopLevelChildren(
        &env,
        "(function f(o) { o.b = o.a; o.m(); return o.c.d; })",
    );
    defer fn_bc.deinit(env.rt);
    const child = try expectFunctionConstant(fn_bc, 0);
    const count = child.propSiteCount();
    try std.testing.expect(count >= 5);
    // A function is created without its site array; the first miss of the
    // first activation allocates it (`materializePropSites`).
    try std.testing.expect(child.propSiteCache(0) == null);
    const materialized = @constCast(child).materializePropSites(env.rt) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, count), materialized.len);
    try std.testing.expectEqual(materialized.ptr, @constCast(child).materializePropSites(env.rt).?.ptr);

    const code = child.byteCode();
    var pc: usize = 0;
    var seen: [256]bool = @splat(false);
    var sites: usize = 0;
    while (pc < code.len) {
        const size = engine.bytecode.opcode.sizeOf(code[pc]);
        try std.testing.expect(size != 0 and pc + size <= code.len);
        if (engine.bytecode.opcode.carriesPropCacheIdx(code[pc])) {
            const idx = code[pc + 5];
            try std.testing.expect(idx < count);
            try std.testing.expect(!seen[idx]);
            seen[idx] = true;
            sites += 1;
            const slot = child.propSiteCache(idx) orelse return error.TestExpectedEqual;
            try std.testing.expectEqual(
                @intFromPtr(child.propSiteCache(0).?) + @as(usize, idx) * @sizeOf(engine.bytecode.PropSiteCache),
                @intFromPtr(slot),
            );
            try std.testing.expectEqual(@as(u64, 0), slot.guard_key);
            try std.testing.expectEqual(@as(u64, 0), slot.proto_key);
            try std.testing.expectEqual(@as(u8, 0), slot.misses);
            try std.testing.expectEqual(@backingInt(engine.bytecode.PropSiteCache.State.empty), slot.state);
        }
        pc += size;
    }
    try std.testing.expectEqual(@as(usize, count), sites);
    try std.testing.expect(child.propSiteCache(@intCast(count)) == null);
    try std.testing.expect(child.propSiteCache(engine.bytecode.PropSiteCache.no_cache_idx) == null);
    // The root expression (`fclosure` + return) reads no property of its own.
    try std.testing.expectEqual(@as(u16, 0), fn_bc.fb.propSiteCount());
}

test "prop-site cache: sites past the 255-slot budget carry the no-cache index" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var source = ByteList.empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "(function f(o) { var s = 0;");
    var n: usize = 0;
    while (n < 300) : (n += 1) try source.appendSlice(std.testing.allocator, " s += o.a;");
    try source.appendSlice(std.testing.allocator, " return s; })");
    var fn_bc = try parseExprWithTopLevelChildren(&env, source.items);
    defer fn_bc.deinit(env.rt);
    const child = try expectFunctionConstant(fn_bc, 0);
    try std.testing.expectEqual(@as(u16, 255), child.propSiteCount());
    try std.testing.expectEqual(@as(usize, 255), (@constCast(child).materializePropSites(env.rt) orelse return error.TestExpectedEqual).len);

    const code = child.byteCode();
    var pc: usize = 0;
    var next: usize = 0;
    while (pc < code.len) {
        const size = engine.bytecode.opcode.sizeOf(code[pc]);
        try std.testing.expect(size != 0 and pc + size <= code.len);
        if (engine.bytecode.opcode.carriesPropCacheIdx(code[pc])) {
            const expected: u8 = if (next < 255) @intCast(next) else engine.bytecode.PropSiteCache.no_cache_idx;
            try std.testing.expectEqual(expected, code[pc + 5]);
            if (next < 255) {
                try std.testing.expect(child.propSiteCache(code[pc + 5]) != null);
            } else {
                try std.testing.expect(child.propSiteCache(code[pc + 5]) == null);
            }
            next += 1;
        }
        pc += size;
    }
    try std.testing.expectEqual(@as(usize, 300), next);
}

test "F4: tagged template tag`a${x}b${y}c` argc = 3 (template + 2 subs)" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "tag`a${x}b${y}c`");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.call3, fn_bc.code[fn_bc.code.len - 1]);
}

test "F4: optional call without chain receiver a?.()(b) — chain only on first call" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    // After a?.(), the chain ends. The trailing (b) call is unconditional.
    var fn_bc = try parseExpr(&env, "a?.()(b)");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.dup, op.is_undefined_or_null, op.if_false8, op.drop, op.undefined, op.return_undef, op.call0, op.get_var, op.call1 });
}

// ---- F4 slice 5: template literals -----------------------------------

test "F4: no-substitution template `hello` lowers to push_atom_value" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "`hello`");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 5), fn_bc.code.len);
    try std.testing.expectEqual(op.push_atom_value, fn_bc.code[0]);
}

test "F4: empty template `` lowers to push_empty_string" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "``");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 1), fn_bc.code.len);
    try std.testing.expectEqual(op.push_empty_string, fn_bc.code[0]);
}

test "F4: simple template with one substitution uses get_field2 concat + call_method" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "`a${b}c`");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_atom_value, op.get_field2, op.get_var, op.push_atom_value, op.call_method });
    try std.testing.expectEqual(@as(u16, 2), readU16AtOpcode(fn_bc.code, 19));
}

test "F4: returned interpolated template carries QuickJS tail-call source provenance" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var parsed = try compileForTest(
        env.rt,
        \\function escapeKey(key) {
        \\  return `[${String(key)}]`;
        \\}
    ,
        .{ .mode = .script, .filename = "returned-template.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const child = findFunctionConstantNamed(&parsed, env.rt, "escapeKey") orelse
        return error.TestExpectedEqual;
    const call_pc = firstSemanticOpcodeOffset(child.byteCode(), op.tail_call_method) orelse
        return error.TestExpectedEqual;
    const source_loc = try engine.bytecode.pipeline.pc2line.findSourceLocation(
        child.pc2lineBuf(),
        @intCast(call_pc),
    );
    try std.testing.expectEqual(@as(i32, 2), source_loc.line_num);
    try std.testing.expectEqual(@as(i32, 3), source_loc.col_num);
}

test "F4: empty-head template `${b}` skips middle/tail empty strings" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    // `${b}` lowers to:
    //   push_empty_string    (1)
    //   get_field2 concat    (6, W1 cache_idx)
    //   get_var b            (5)
    //   call_method 1        (3)
    // Middle/tail empty strings with depth>0 are skipped (mirrors
    // `quickjs.c` `else { JS_FreeValue; }` branch).
    var fn_bc = try parseExpr(&env, "`${b}`");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_empty_string, op.get_field2, op.get_var, op.call_method });
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, 10));
}

test "F4: template with two substitutions accumulates argc correctly" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    // `a${b}c${d}e` →
    //   push_atom_value "a"   (5)
    //   get_field2 concat     (6, W1 cache_idx)
    //   get_var b             (5)
    //   push_atom_value "c"   (5)
    //   get_var d             (5)
    //   push_atom_value "e"   (5)
    //   call_method 4         (3)
    var fn_bc = try parseExpr(&env, "`a${b}c${d}e`");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_atom_value, op.get_field2, op.get_var, op.push_atom_value, op.get_var, op.push_atom_value, op.call_method });
    try std.testing.expectEqual(@as(u16, 4), readU16AtOpcode(fn_bc.code, 27));
}

// ---- F4 slice 6: spread in calls and arrays --------------------------

test "F4: spread call f(...x) emits spread_args + apply 0" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    for ([_][]const u8{ "f(...x)", "f(...x,)" }) |source| {
        var fn_bc = try parseExpr(&env, source);
        defer fn_bc.deinit(env.rt);

        try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.spread_args, op.undefined, op.swap, op.apply });
        try std.testing.expectEqual(@as(u16, 0), readU16AtOpcode(fn_bc.code, 9));
    }
}

test "F4: mixed spread call f(a, ...b) starts array_from with leading count" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "f(a, ...b)");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.array_from, op.push_1, op.get_var, op.append, op.drop, op.undefined, op.swap, op.apply });
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, 6));
    try std.testing.expectEqual(@as(u16, 0), readU16AtOpcode(fn_bc.code, 17));
}

test "F4: trailing element after spread uses define_array_el + inc" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    // f(...a, b): the array and its index go under the iterable, which was
    // evaluated first in case it turned out to be the whole list.
    //   get_var f          (5)
    //   get_var a          (5)
    //   array_from 0       (3)
    //   swap               (1)
    //   push_i32 0         (5)
    //   swap               (1)
    //   append             (1)
    //   get_var b          (5)
    //   define_array_el    (1)
    //   inc                (1)
    //   drop               (1)
    //   undefined          (1)
    //   swap               (1)
    //   apply 0            (3)
    var fn_bc = try parseExpr(&env, "f(...a, b)");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_var, op.array_from, op.swap, op.push_0, op.swap, op.append, op.get_var, op.define_array_el, op.inc, op.drop, op.undefined, op.swap, op.apply });
}

test "F4: method call with spread obj.m(...x) uses perm3 + apply 0" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    // Expected:
    //   get_var obj          (5)
    //   get_field2 m         (5)
    //   get_var x            (5)
    //   spread_args          (1)
    //   perm3                (1)
    //   apply 0              (3)
    var fn_bc = try parseExpr(&env, "obj.m(...x)");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.get_field2, op.get_var, op.spread_args, op.perm3, op.apply });
}

test "F4: new with spread new X(...args) uses apply with is_new=1" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "new X(...args)");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.apply, fn_bc.code[fn_bc.code.len - 3]);
    const is_new = std.mem.readInt(u16, fn_bc.code[fn_bc.code.len - 2 ..][0..2], .little);
    try std.testing.expectEqual(@as(u16, 1), is_new);
}

test "F4: array literal spread [...a] starts with array_from 0 + push_i32 0" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "[...a]");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.array_from, op.push_0, op.get_var, op.append, op.ext0, op.put_field });
}

test "F4: array literal mixed spread [a, ...b, c] uses define_array_el+inc" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "[a, ...b, c]");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.array_from, op.push_1, op.get_var, op.append, op.get_var, op.define_array_el, op.inc, op.ext0, op.put_field });
}

test "F4: template with empty middle still emits call_method with correct argc" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    // `${b}${c}` — empty head emits push_empty_string + get_field2 concat;
    // empty middle is skipped; empty tail is skipped.
    //   push_empty_string   (1)
    //   get_field2 concat   (6, W1 cache_idx)
    //   get_var b           (5)
    //   get_var c           (5)
    //   call_method 2       (3)
    var fn_bc = try parseExpr(&env, "`${b}${c}`");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.push_empty_string, op.get_field2, op.get_var, op.get_var, op.call_method });
    try std.testing.expectEqual(@as(u16, 2), readU16AtOpcode(fn_bc.code, 13));
}

// ---- F5: Statement parsing tests -------------------------------------

test "F5: empty statement" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, ";");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 0), fn_bc.code.len);
}

test "F5: block statement folds only the final expression discard" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "{ x; y; }");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.drop, op.get_var });
}

test "F5: return statement without value" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseFunctionBodyStatement(&env, "return;");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 1), fn_bc.code.len);
    try std.testing.expectEqual(op.return_undef, fn_bc.code[0]);
}

test "F5: return statement with value" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseFunctionBodyStatement(&env, "return x;");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.@"return" });
}

test "F5: return comma and conditional expressions follow terminal goto folding" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const cases = [_]struct {
        source: []const u8,
        return_count: usize,
    }{
        .{ .source = "return a, b;", .return_count = 1 },
        .{ .source = "return a ? b : c, d;", .return_count = 1 },
        .{ .source = "return a, b ? c : d;", .return_count = 2 },
        .{ .source = "return (a, (b, c));", .return_count = 1 },
        .{ .source = "return c ? g() : h()\n, 42;", .return_count = 1 },
    };
    for (cases) |case| {
        var fn_bc = try parseFunctionBodyStatement(&env, case.source);
        defer fn_bc.deinit(env.rt);
        try std.testing.expectEqual(case.return_count, countOpcode(fn_bc.code, op.@"return"));
        // comma/conditional returns are not `call; return` so qjs:34947 does not fold.
    }
}

test "F5: return conditional expression folds the then goto to a plain return" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseFunctionBodyStatement(&env, "return p ? f() : g();");
    defer fn_bc.deinit(env.rt);

    // Shared `return` after both arms: qjs:34947 does not look through goto,
    // and a live label on the join return blocks the else-arm fold.
    try std.testing.expectEqual(@as(usize, 2), countCalls(fn_bc.code));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(fn_bc.code, op.tail_call));
    try std.testing.expectEqual(@as(usize, 2), countOpcode(fn_bc.code, op.@"return"));
}

test "F5: strict return call folds to tail_call plus return; sloppy stays call" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    // Strict-only PTC ruling (2026-08-18): the plain-call fold requires a
    // strict function so sloppy stack semantics keep matching QuickJS.
    var strict_bc = try parseStrictFunctionBodyStatement(&env, "return f(\"\");");
    defer strict_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 1), countOpcode(strict_bc.code, op.tail_call));
    try std.testing.expectEqual(@as(usize, 0), countCalls(strict_bc.code));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(strict_bc.code, op.@"return"));

    var sloppy_bc = try parseFunctionBodyStatement(&env, "return f(\"\");");
    defer sloppy_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 0), countOpcode(sloppy_bc.code, op.tail_call));
    try std.testing.expectEqual(@as(usize, 1), countCalls(sloppy_bc.code));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(sloppy_bc.code, op.@"return"));
}

test "F5: return method call folds to tail_call_method plus return" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseFunctionBodyStatement(&env, "return obj.method(\"\");");
    defer fn_bc.deinit(env.rt);

    const string_op = if (engine.compiler.resolve_labels.default_layout == .short) op.push_empty_string else op.push_atom_value;
    try expectOpcodeSequence(fn_bc.code, &.{
        op.get_var,
        op.get_field2,
        string_op,
        op.tail_call_method,
        op.@"return",
    });
    const string_pc = engine.bytecode.opcode.sizeOf(op.get_var) + engine.bytecode.opcode.sizeOf(op.get_field2);
    if (string_op == op.push_atom_value) {
        try std.testing.expectEqual(core.atom.ids.empty_string.raw(), readU32(fn_bc.code, string_pc + 1));
    }
    const call_pc = string_pc + engine.bytecode.opcode.sizeOf(string_op);
    try std.testing.expectEqual(@as(u16, 1), readU16AtOpcode(fn_bc.code, call_pc));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(fn_bc.code, op.tail_call_method));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(fn_bc.code, op.call_method));
}

test "F5: throw statement" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "throw x;");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.throw });
}

test "F5: if statement without else" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "if (x) y;");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.if_false8, op.get_var, op.drop });
    const if_false_target = readRelTarget32(fn_bc.code, 3);
    try std.testing.expectEqual(fn_bc.code.len, if_false_target);
}

test "F5: constant test conditions reach the final QuickJS fold" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const cases = [_]struct {
        source: []const u8,
        expected: []const u8,
    }{
        .{ .source = "if (true) x;", .expected = &.{ op.get_var, op.drop } },
        .{ .source = "if (false) x;", .expected = &.{} },
        .{ .source = "if (null) x;", .expected = &.{} },
        .{ .source = "if (0) x;", .expected = &.{} },
        .{ .source = "if (1) x;", .expected = &.{ op.get_var, op.drop } },
        .{ .source = "if (void 0) x;", .expected = &.{} },
    };
    for (cases) |case| {
        var fn_bc = try parseStatement(&env, case.source);
        defer fn_bc.deinit(env.rt);
        try expectOpcodeSequence(fn_bc.code, case.expected);
    }
}

test "W5: constant tests prune only the QuickJS-selected control-flow arm" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const cases = [_]struct {
        source: []const u8,
        name: []const u8,
        expected: []const u8,
        retained_goto: bool = false,
    }{
        .{
            .source = "function constFalse(){ if (false) x; }",
            .name = "constFalse",
            .expected = &.{op.return_undef},
        },
        .{
            .source = "function constTrueElse(){ if (true) x; else y; }",
            .name = "constTrueElse",
            .expected = &.{ op.get_var, op.drop, op.return_undef },
        },
        .{
            .source = "function constFalseThen(){ if (false) x; y(); }",
            .name = "constFalseThen",
            .expected = &.{ op.goto8, op.get_var, op.call0, op.return_undef },
            .retained_goto = true,
        },
        .{
            .source = "function constRawNext(){ if (false); y(); }",
            .name = "constRawNext",
            .expected = &.{ op.get_var, op.call0, op.return_undef },
        },
    };

    for (cases) |case| {
        var root = try parseStatementWithTopLevelChildren(&env, case.source);
        defer root.deinit(env.rt);
        const child = findFunctionConstantNamed(&root, env.rt, case.name) orelse return error.TestExpectedEqual;
        try expectOpcodeSequence(child.byteCode(), case.expected);
        if (case.retained_goto) {
            try std.testing.expectEqual(@as(usize, 2), readRelTarget32(child.byteCode(), 0));
        }
    }
}

test "F5: if statement with else" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "if (x) y; else z;");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.if_false8, op.get_var, op.drop, op.return_undef, op.get_var, op.drop });
    const if_false_target = readRelTarget32(fn_bc.code, 3);
    try std.testing.expectEqual(@as(usize, 10), if_false_target);
}

test "W5: final branches normalize at QuickJS instruction boundaries" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const cases = [_]struct {
        source: []const u8,
        name: []const u8,
        expected: []const u8,
        branch_pc: ?usize,
        branch_target: ?usize,
    }{
        .{
            .source = "function ifNext(x){ if (x); }",
            .name = "ifNext",
            .expected = &.{ op.get_arg0, op.drop, op.return_undef },
            .branch_pc = null,
            .branch_target = null,
        },
        .{
            .source = "function invert(x){ if (x); else x; }",
            .name = "invert",
            .expected = &.{ op.get_arg0, op.if_true8, op.get_arg0, op.drop, op.return_undef },
            .branch_pc = 1,
            .branch_target = 5,
        },
        .{
            .source = "function gotoNext(x){ if (x) x; else; }",
            .name = "gotoNext",
            .expected = &.{ op.get_arg0, op.if_false8, op.get_arg0, op.drop, op.return_undef },
            .branch_pc = 1,
            .branch_target = 5,
        },
        .{
            .source = "function keepBoth(x){ if (x) x; else x = 1; }",
            .name = "keepBoth",
            .expected = &.{
                op.get_arg0,
                op.if_false8,
                op.get_arg0,
                op.drop,
                op.return_undef,
                op.push_1,
                op.put_arg0,
                op.return_undef,
            },
            .branch_pc = 1,
            .branch_target = 6,
        },
    };

    for (cases) |case| {
        var root = try parseStatementWithTopLevelChildren(&env, case.source);
        defer root.deinit(env.rt);
        const child = findFunctionConstantNamed(&root, env.rt, case.name) orelse return error.TestExpectedEqual;
        try expectOpcodeSequence(child.byteCode(), case.expected);
        if (case.branch_pc) |branch_pc| {
            try std.testing.expectEqual(case.branch_target.?, readRelTarget32(child.byteCode(), branch_pc));
        }
    }
}

test "W5: production with atom-label target threads past destructuring fallback goto" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const y_atom = try env.rt.internAtom("y");

    var root = try parseStatementWithTopLevelChildren(
        &env,
        "function withThread(obj, y) { with (obj) { [x] = y; } }",
    );
    defer root.deinit(env.rt);
    const child = findFunctionConstantNamed(&root, env.rt, "withThread") orelse return error.TestExpectedEqual;
    const code = child.byteCode();

    var with_pc: ?usize = null;
    var loop_entry: ?usize = null;
    var fallback_goto_pc: ?usize = null;
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode_id = code[pc];
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        try std.testing.expect(size != 0 and pc + size <= code.len);
        if (opcode_id == op.dyn_env_probe and
            std.mem.readInt(u32, code[pc + 1 ..][0..4], .little) == y_atom.raw())
        {
            with_pc = pc;
        } else if (opcode_id == op.dup and pc + 1 < code.len and code[pc + 1] == op.for_of_start) {
            loop_entry = pc;
        } else if (opcode_id == op.goto8 or opcode_id == op.goto16 or opcode_id == op.goto) {
            if (with_pc != null) fallback_goto_pc = pc;
        }
        pc += size;
    }

    const probe_pc = with_pc orelse return error.TestExpectedEqual;
    const expected_target = loop_entry orelse return error.TestExpectedEqual;
    const target_i64 =
        @as(i64, @intCast(probe_pc + 5)) +
        @as(i64, std.mem.readInt(i32, code[probe_pc + 5 ..][0..4], .little));
    try std.testing.expect(target_i64 >= 0);
    const probe_target: usize = @intCast(target_i64);

    // Pinned QuickJS phase 2 emits `dyn_env_probe y, L, read; get_arg y; L: goto
    // destructure`. resolve_labels retargets the taken edge straight to the
    // destructuring entry while retaining the fallback path's own goto.
    try std.testing.expect(expected_target < probe_pc);
    try std.testing.expectEqual(expected_target, probe_target);
    try std.testing.expectEqual(op.dup, code[probe_target]);
    const fallback_pc = fallback_goto_pc orelse return error.TestExpectedEqual;
    try std.testing.expect(fallback_pc > probe_pc);
    try std.testing.expectEqual(expected_target, readRelTarget32(code, fallback_pc));
}

test "F5: while statement" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "while (x) y;");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.if_false8, op.get_var, op.drop, op.goto8 });
    // Last instruction must be a backward goto to offset 0 (loop top).
    const last_goto = fn_bc.code.len - engine.bytecode.opcode.sizeOf(op.goto8);
    try std.testing.expectEqual(op.goto8, fn_bc.code[last_goto]);
    const back_target = readRelTarget32(fn_bc.code, last_goto);
    try std.testing.expectEqual(@as(usize, 0), back_target);
    const if_false_target = readRelTarget32(fn_bc.code, 3);
    try std.testing.expectEqual(fn_bc.code.len, if_false_target);
}

test "F5: do-while statement" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "do { y; } while (x);");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{ op.get_var, op.drop, op.get_var, op.if_true8 });
    try std.testing.expectEqual(@as(usize, 0), readRelTarget32(fn_bc.code, 7));
}

test "F5: for update moves optional chain code with atom operands" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "for (; true; obj?.a?.[touched++]) ;");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 2), countOpcode(fn_bc.code, op.is_undefined_or_null));
}

test "F5: final expression statement discard folds into the terminator" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "x;");
    defer fn_bc.deinit(env.rt);

    try expectOpcodeSequence(fn_bc.code, &.{op.get_var});
}

test "W5: numeric discarded immediates respect statement and completion boundaries" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const immediate_statements = [_][]const u8{
        "0;",
        "1;",
        "7;",
        "8;",
        "127;",
        "128;",
        "32767;",
        "32768;",
        "2147483647;",
    };
    for (immediate_statements) |source| {
        var fn_bc = try parseStatement(&env, source);
        defer fn_bc.deinit(env.rt);
        try std.testing.expectEqual(@as(usize, 0), fn_bc.code.len);
    }

    var large_number = try parseStatement(&env, "2147483648;");
    defer large_number.deinit(env.rt);
    // The generic drop; return_undef rule removes only the tail drop.
    try expectOpcodeSequence(large_number.code, &.{op.push_const8});

    var bigint = try parseStatement(&env, "1n;");
    defer bigint.deinit(env.rt);
    // BigInt is not in the numeric-immediate discard family and remains live.
    try expectOpcodeSequence(bigint.code, &.{op.push_bigint_i32});

    var negative_bigint_root = try parseStatementWithTopLevelChildren(&env, "function bigintNegative(){ (-1n); }");
    defer negative_bigint_root.deinit(env.rt);
    const negative_bigint = findFunctionConstantNamed(&negative_bigint_root, env.rt, "bigintNegative") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualSlices(u8, &.{op.return_undef}, negative_bigint.byteCode());

    var large_negative_bigint_root = try parseStatementWithTopLevelChildren(&env, "function bigintLargeNegative(){ (-2147483648n); }");
    defer large_negative_bigint_root.deinit(env.rt);
    const large_negative_bigint = findFunctionConstantNamed(&large_negative_bigint_root, env.rt, "bigintLargeNegative") orelse return error.TestExpectedEqual;
    try expectOpcodeSequence(large_negative_bigint.byteCode(), &.{ op.push_const8, op.neg, op.return_undef });

    var tail_root = try parseStatementWithTopLevelChildren(&env, "function numericTail(){ (1); }");
    defer tail_root.deinit(env.rt);
    const tail = findFunctionConstantNamed(&tail_root, env.rt, "numericTail") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualSlices(u8, &.{op.return_undef}, tail.byteCode());

    var negative_root = try parseStatementWithTopLevelChildren(&env, "function numericNegative(){ (-1); }");
    defer negative_root.deinit(env.rt);
    const negative = findFunctionConstantNamed(&negative_root, env.rt, "numericNegative") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualSlices(u8, &.{op.return_undef}, negative.byteCode());

    var negative_zero_root = try parseStatementWithTopLevelChildren(&env, "function numericNegativeZero(){ (-0); }");
    defer negative_zero_root.deinit(env.rt);
    const negative_zero = findFunctionConstantNamed(&negative_zero_root, env.rt, "numericNegativeZero") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualSlices(u8, &.{ op.push_0, op.neg, op.return_undef }, negative_zero.byteCode());

    var min_root = try parseStatementWithTopLevelChildren(&env, "function numericMin(){ (-2147483648); }");
    defer min_root.deinit(env.rt);
    const min = findFunctionConstantNamed(&min_root, env.rt, "numericMin") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualSlices(u8, &.{ op.push_const8, 0, op.neg, op.return_undef }, min.byteCode());
    try std.testing.expectEqual(@as(usize, 1), min.cpoolSlice().len);

    var plus_root = try parseStatementWithTopLevelChildren(&env, "function numericPlus(){ (+1); }");
    defer plus_root.deinit(env.rt);
    const plus = findFunctionConstantNamed(&plus_root, env.rt, "numericPlus") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualSlices(u8, &.{ op.push_1, op.to_number, op.return_undef }, plus.byteCode());

    var control_root = try parseStatementWithTopLevelChildren(&env, "function numericControl(x){ if (x) (1); return x; }");
    defer control_root.deinit(env.rt);
    const control = findFunctionConstantNamed(&control_root, env.rt, "numericControl") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), countIntegerPushValue(control.byteCode(), 1));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(control.byteCode(), op.drop));

    var update_root = try parseStatementWithTopLevelChildren(&env, "function numericUpdate(x){ for (; x; (1)) { x = 0; } return x; }");
    defer update_root.deinit(env.rt);
    const update = findFunctionConstantNamed(&update_root, env.rt, "numericUpdate") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), countIntegerPushValue(update.byteCode(), 1));

    var completion = try compileForTest(env.rt, "1", .{
        .mode = .script,
        .filename = "<repl>",
        .return_completion = true,
    });
    defer completion.deinit();
    try std.testing.expectEqual(@as(usize, 1), countIntegerPushValue(completion.byteCode(), 1));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(completion.byteCode(), op.drop));
    try std.testing.expectEqual(op.@"return", completion.byteCode()[completion.byteCode().len - 1]);

    var module = try compileForTest(env.rt, "1;", .{ .mode = .module, .filename = "numeric-discard.mjs" });
    defer module.deinit();
    try std.testing.expectEqual(@as(usize, 0), countIntegerPushValue(module.byteCode(), 1));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(module.byteCode(), op.drop));
    try std.testing.expectEqual(op.return_undef, module.byteCode()[module.byteCode().len - 1]);
}

test "W5: tagged-int numeric strings use cpool without changing other string producers" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var parsed = try compileForTest(
        env.rt,
        \\function numericString() {
        \\  return "123" +
        \\    1.5;
        \\}
        \\function numericTemplate() { return `456`; }
        \\function ordinaryString() { return "01"; }
        \\function ordinaryTemplate() { return `plain-template`; }
        \\function taggedTemplate(tag) { return tag`789`; }
    ,
        .{ .mode = .script, .filename = "tagged-int-string-cpool.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const numeric_string = findFunctionConstantNamed(&parsed, env.rt, "numericString") orelse return error.TestExpectedEqual;
    const numeric_code = numeric_string.byteCode();
    const numeric_constants = numeric_string.cpoolSlice();
    try std.testing.expectEqual(@as(usize, 2), numeric_constants.len);
    try std.testing.expectEqual(@as(usize, 0), countOpcode(numeric_code, op.push_atom_value));

    const string_pc = firstSemanticOpcodeOffset(numeric_code, op.push_const) orelse return error.TestExpectedEqual;
    const number_pc = string_pc + engine.bytecode.opcode.sizeOf(numeric_code[string_pc]);
    try expectSemanticOpcodeAt(numeric_code, number_pc, op.push_const);
    try std.testing.expectEqual(@as(u32, 0), readConstIndexAtOpcode(numeric_code, string_pc));
    try std.testing.expectEqual(@as(u32, 1), readConstIndexAtOpcode(numeric_code, number_pc));

    const numeric_string_value = numeric_constants[0].asStringBodyRaw() orelse return error.TestExpectedEqual;
    try std.testing.expect(numeric_string_value.eqlBytes("123"));
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), numeric_constants[1].as(.float64).?, 0.0);

    const string_source = try engine.bytecode.pipeline.pc2line.findSourceLocation(
        numeric_string.pc2lineBuf(),
        @intCast(string_pc),
    );
    // QuickJS literal pushes are source-less.  Until the binary `+` event,
    // both constants retain the function-entry source coordinate.
    try std.testing.expectEqual(@as(i32, 1), string_source.line_num);
    try std.testing.expectEqual(@as(i32, 1), string_source.col_num);
    const number_source = try engine.bytecode.pipeline.pc2line.findSourceLocation(
        numeric_string.pc2lineBuf(),
        @intCast(number_pc),
    );
    try std.testing.expectEqual(@as(i32, 1), number_source.line_num);
    try std.testing.expectEqual(@as(i32, 1), number_source.col_num);

    const add_pc = firstSemanticOpcodeOffset(numeric_code, op.add) orelse return error.TestExpectedEqual;
    const add_source = try engine.bytecode.pipeline.pc2line.findSourceLocation(
        numeric_string.pc2lineBuf(),
        @intCast(add_pc),
    );
    try std.testing.expectEqual(@as(i32, 2), add_source.line_num);
    try std.testing.expectEqual(@as(i32, 16), add_source.col_num);
    const return_pc = firstSemanticOpcodeOffset(numeric_code, op.@"return") orelse return error.TestExpectedEqual;
    const return_source = try engine.bytecode.pipeline.pc2line.findSourceLocation(
        numeric_string.pc2lineBuf(),
        @intCast(return_pc),
    );
    try std.testing.expectEqual(@as(i32, 2), return_source.line_num);
    try std.testing.expectEqual(@as(i32, 3), return_source.col_num);

    const numeric_template = findFunctionConstantNamed(&parsed, env.rt, "numericTemplate") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), numeric_template.cpoolSlice().len);
    try std.testing.expectEqual(@as(usize, 1), countSemanticOpcode(numeric_template.byteCode(), op.push_const));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(numeric_template.byteCode(), op.push_atom_value));
    const numeric_template_value = numeric_template.cpoolSlice()[0].asStringBodyRaw() orelse return error.TestExpectedEqual;
    try std.testing.expect(numeric_template_value.eqlBytes("456"));

    const ordinary_string = findFunctionConstantNamed(&parsed, env.rt, "ordinaryString") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), ordinary_string.cpoolSlice().len);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(ordinary_string.byteCode(), op.push_atom_value));

    const ordinary_template = findFunctionConstantNamed(&parsed, env.rt, "ordinaryTemplate") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), ordinary_template.cpoolSlice().len);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(ordinary_template.byteCode(), op.push_atom_value));

    const tagged_template = findFunctionConstantNamed(&parsed, env.rt, "taggedTemplate") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), tagged_template.cpoolSlice().len);
    try std.testing.expect(tagged_template.cpoolSlice()[0].is(.object));
}

test "W5: string discard follows QuickJS atom and completion boundaries" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var raw_empty = try parseRawStatement(&env, "\"\";");
    defer raw_empty.deinit(env.rt);
    const raw_empty_pc = (try findPhase1Opcode(raw_empty.code, op.push_atom_value, 0)) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(core.atom.ids.empty_string.raw(), readU32(raw_empty.code, raw_empty_pc + 1));
    try std.testing.expectEqualSlices(core.Atom, &.{core.atom.ids.empty_string}, raw_empty.atom_operands);

    var raw_tagged = try parseRawExprWithRuntime(&env, "\"123\"");
    defer raw_tagged.deinit(env.rt);
    const raw_tagged_pc = (try findPhase1Opcode(raw_tagged.code, op.push_const, 0)) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u32, 0), readConstIndexAtOpcode(raw_tagged.code, raw_tagged_pc));
    try std.testing.expectEqual(@as(usize, 0), raw_tagged.atom_operands.len);
    try std.testing.expectEqual(@as(usize, 1), raw_tagged.constants.values.len);
    const raw_tagged_string = raw_tagged.constants.values[0].asStringBodyRaw() orelse return error.TestExpectedEqual;
    try std.testing.expect(raw_tagged_string.eqlBytes("123"));

    var raw_tagged_template = try parseRawExprWithRuntime(&env, "`456`");
    defer raw_tagged_template.deinit(env.rt);
    const raw_tagged_template_pc = (try findPhase1Opcode(raw_tagged_template.code, op.push_const, 0)) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u32, 0), readConstIndexAtOpcode(raw_tagged_template.code, raw_tagged_template_pc));
    try std.testing.expectEqual(@as(usize, 0), raw_tagged_template.atom_operands.len);
    try std.testing.expectEqual(@as(usize, 1), raw_tagged_template.constants.values.len);
    const raw_tagged_template_string = raw_tagged_template.constants.values[0].asStringBodyRaw() orelse return error.TestExpectedEqual;
    try std.testing.expect(raw_tagged_template_string.eqlBytes("456"));

    var raw_empty_template = try parseRawStatement(&env, "``;");
    defer raw_empty_template.deinit(env.rt);
    const raw_template_pc = (try findPhase1Opcode(raw_empty_template.code, op.push_atom_value, 0)) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(core.atom.ids.empty_string.raw(), readU32(raw_empty_template.code, raw_template_pc + 1));
    try std.testing.expectEqualSlices(core.Atom, &.{core.atom.ids.empty_string}, raw_empty_template.atom_operands);

    var ordinary = try parseStatement(&env, "\"hello\";");
    defer ordinary.deinit(env.rt);
    try std.testing.expectEqual(@as(usize, 0), ordinary.code.len);
    try std.testing.expectEqual(@as(usize, 0), ordinary.atom_operands.len);

    var empty = try parseStatement(&env, "\"\";");
    defer empty.deinit(env.rt);
    try std.testing.expectEqual(@as(usize, 0), empty.code.len);
    try std.testing.expectEqual(@as(usize, 0), empty.atom_operands.len);

    var live_empty_template = try parseExpr(&env, "``");
    defer live_empty_template.deinit(env.rt);
    try std.testing.expectEqualSlices(u8, &.{op.push_empty_string}, live_empty_template.code);
    try std.testing.expectEqual(@as(usize, 0), live_empty_template.atom_operands.len);

    var empty_matching_regexp = try compileForTest(env.rt, "/(?:)/;", .{
        .mode = .script,
        .filename = "empty-regexp.js",
    });
    defer empty_matching_regexp.deinit();
    try std.testing.expectEqual(@as(usize, 0), countOpcode(empty_matching_regexp.byteCode(), op.push_atom_value));
    try std.testing.expectEqual(@as(usize, 2), countSemanticOpcode(empty_matching_regexp.byteCode(), op.push_const));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(empty_matching_regexp.byteCode(), op.regexp));
    try std.testing.expectEqual(@as(usize, 2), empty_matching_regexp.constants().len);

    var tagged_root = try compileForTest(
        env.rt,
        "function numericStringDiscard(){ 0; \"123\"; return 0; }",
        .{ .mode = .script, .filename = "numeric-string-discard.js" },
    );
    defer tagged_root.deinit();
    const tagged = findFunctionConstantNamed(&tagged_root, env.rt, "numericStringDiscard") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), tagged.cpoolSlice().len);
    try std.testing.expectEqual(@as(usize, 1), countSemanticOpcode(tagged.byteCode(), op.push_const));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(tagged.byteCode(), op.drop));

    var discarded_root = try parseStatementWithTopLevelChildren(
        &env,
        "function stringDiscard(value){ 0; \"hello\"; \"\"; return value; }",
    );
    defer discarded_root.deinit(env.rt);
    const discarded = findFunctionConstantNamed(&discarded_root, env.rt, "stringDiscard") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), countSemanticOpcode(discarded.byteCode(), op.push_atom_value));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(discarded.byteCode(), op.drop));

    var boundary_root = try compileForTest(
        env.rt,
        \\function stringTemplate(value){ 0; `${value}`; return value; }
        \\function stringConcat(value){ 0; "a" + value; return value; }
        \\function stringFolded(value){ 0; "a" + "b"; return value; }
        \\function stringSymbol(makeSymbol, value){ makeSymbol("hello"); return value; }
        \\function stringEval(){ return eval("\"hello\""); }
    ,
        .{ .mode = .script, .filename = "string-boundaries.js" },
    );
    defer boundary_root.deinit();

    const template = findFunctionConstantNamed(&boundary_root, env.rt, "stringTemplate") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), countSemanticOpcode(template.byteCode(), op.push_atom_value));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(template.byteCode(), op.call_method));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(template.byteCode(), op.drop));

    const concat = findFunctionConstantNamed(&boundary_root, env.rt, "stringConcat") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), countSemanticOpcode(concat.byteCode(), op.push_atom_value));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(concat.byteCode(), op.add));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(concat.byteCode(), op.drop));

    // Two literals fold into one, which then discards like any literal.
    const folded = findFunctionConstantNamed(&boundary_root, env.rt, "stringFolded") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), countSemanticOpcode(folded.byteCode(), op.push_atom_value));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(folded.byteCode(), op.add));

    const symbol = findFunctionConstantNamed(&boundary_root, env.rt, "stringSymbol") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), countSemanticOpcode(symbol.byteCode(), op.push_atom_value));
    try std.testing.expectEqual(@as(usize, 1), countSemanticOpcode(symbol.byteCode(), op.call));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(symbol.byteCode(), op.drop));

    const eval_fn = findFunctionConstantNamed(&boundary_root, env.rt, "stringEval") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), countSemanticOpcode(eval_fn.byteCode(), op.push_atom_value));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(eval_fn.byteCode(), op.eval));

    var completion = try compileForTest(env.rt, "\"hello\"", .{
        .mode = .script,
        .filename = "<repl>",
        .return_completion = true,
    });
    defer completion.deinit();
    try std.testing.expectEqual(@as(usize, 1), countSemanticOpcode(completion.byteCode(), op.push_atom_value));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(completion.byteCode(), op.drop));
    try std.testing.expectEqual(op.@"return", completion.byteCode()[completion.byteCode().len - 1]);

    var module = try compileForTest(env.rt, "0; \"hello\"; \"\";", .{
        .mode = .module,
        .filename = "string-discard.mjs",
    });
    defer module.deinit();
    try std.testing.expectEqual(@as(usize, 0), countSemanticOpcode(module.byteCode(), op.push_atom_value));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(module.byteCode(), op.drop));
    try std.testing.expectEqual(op.return_undef, module.byteCode()[module.byteCode().len - 1]);
}

test "F5: labelled break crossing switch drops discriminant" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const cases = [_][]const u8{
        "function f(){ loop: for(;;){ switch(x){ default: break loop; } } }",
        "function* f(){ loop: for(;;){ switch(x){ default: break loop; } } }",
    };
    for (cases) |source| {
        var fn_bc = try parseStatementWithTopLevelChildren(&env, source);
        defer fn_bc.deinit(env.rt);
    }
}

test "F5: switch CaseBlock does not treat a function expression name as a declaration" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var fn_bc = try parseStatementWithTopLevelChildren(&env,
        \\switch (0) {
        \\case 0: (function clash() {}); break;
        \\case 1: let clash;
        \\}
    );
    defer fn_bc.deinit(env.rt);

    try std.testing.expectError(
        error.UnexpectedToken,
        parseStatement(&env, "switch (0) { case 0: let duplicate; case 1: let duplicate; }"),
    );
}

test "F5: labelled break to loop inside switch keeps discriminant stack balanced" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var fn_bc = try parseStatementWithTopLevelChildren(&env,
        \\function f(label, r9, r15) {
        \\  switch (label) {
        \\  case 92:
        \\    label = 93;
        \\    break;
        \\  }
        \\  if (label == 93) label = 104;
        \\  outer: do {
        \\    if (label == 104) {
        \\      if (r9 != 0) {
        \\        loop: while (true) {
        \\          if (r9 <= r15) {
        \\            break loop;
        \\          } else {
        \\            if (!(r9 != 0)) break loop;
        \\          }
        \\        }
        \\      }
        \\    }
        \\  } while (0);
        \\  r9;
        \\}
    );
    defer fn_bc.deinit(env.rt);
}

test "F5: labelled continue inside switch case keeps discriminant stack balanced" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var fn_bc = try parseStatementWithTopLevelChildren(&env,
        \\function f(a, b) {
        \\  while (true) { a = a + 1; if (a > 2) break; }
        \\  switch (b) {
        \\  case 1:
        \\    M: while (true) { if (a) break; continue M; }
        \\  }
        \\  return a;
        \\}
    );
    defer fn_bc.deinit(env.rt);
}

test "F5: labelled continue from nested loop inside switch drops discriminant once" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var fn_bc = try parseStatementWithTopLevelChildren(&env,
        \\function f(a, b) {
        \\  outer: while (true) {
        \\    switch (b) {
        \\    case 1:
        \\      while (true) {
        \\        if (a) continue outer;
        \\        break;
        \\      }
        \\    }
        \\    break;
        \\  }
        \\}
    );
    defer fn_bc.deinit(env.rt);
}

test "F5: var declaration without initializer" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "var x;");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 0), fn_bc.code.len);
    try std.testing.expectEqual(@as(usize, 1), globalDeclarationClosureCount(&fn_bc));
    try std.testing.expect(!globalDeclarationClosureNamed(&fn_bc, env.rt, "x").?.isLexical());
}

test "F5: var declaration with initializer" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "var x = 1;");
    defer fn_bc.deinit(env.rt);

    // Top-level declaration metadata lives in the finalized closure table;
    // only the initializer write remains in the QuickJS-format code stream.
    try std.testing.expectEqual(@as(usize, 4), fn_bc.code.len);
    try std.testing.expectEqual(@as(usize, 1), globalDeclarationClosureCount(&fn_bc));
    try std.testing.expect(!globalDeclarationClosureNamed(&fn_bc, env.rt, "x").?.isLexical());
    try std.testing.expectEqual(op.push_1, fn_bc.code[0]);
    try std.testing.expectEqual(op.put_var, fn_bc.code[fn_bc.code.len - 3]);
}

test "F5: sloppy var initializer captures dynamic reference before RHS" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const name = try env.rt.internAtom("test");
    const x_atom = try env.rt.internAtom("x");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "with (obj) { var x = 1; }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try state.beginProgramEmission();
    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    const code = fdPhase1Code(&state.function_def);
    var make_ref_pc: ?usize = null;
    var rhs_pc: ?usize = null;
    var put_ref_pc: ?usize = null;
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode_id = code[pc];
        if (opcode_id == op.scope_make_ref and
            std.mem.readInt(u32, code[pc + 1 ..][0..4], .little) == x_atom.raw())
        {
            make_ref_pc = pc;
        } else if (opcode_id == op.push_1 or
            (opcode_id == op.push_i32 and std.mem.readInt(i32, code[pc + 1 ..][0..4], .little) == 1))
        {
            rhs_pc = pc;
        } else if (opcode_id == op.put_ref_value) {
            put_ref_pc = pc;
        }
        const size = engine.bytecode.opcode.sizeOfPhase1(opcode_id);
        try std.testing.expect(size != 0);
        pc += size;
    }

    try std.testing.expect((make_ref_pc orelse return error.TestExpectedEqual) < (rhs_pc orelse return error.TestExpectedEqual));
    try std.testing.expect(rhs_pc.? < (put_ref_pc orelse return error.TestExpectedEqual));
    // The make_ref aux operand names the LabelId the reference tail is
    // published at. It binds on the single instruction that immediately
    // precedes the consumer, which is the exact tail the legacy absolute
    // operand used to point at.
    const label_index = std.mem.readInt(u32, code[make_ref_pc.? + 5 ..][0..4], .little);
    const label_target: usize = fdLabelOffset(&state.function_def, label_index);
    try std.testing.expect(label_target != 0);
    try std.testing.expectEqual(put_ref_pc.? - 1, label_target);
    try std.testing.expectEqual(@as(usize, 1), engine.bytecode.opcode.sizeOfPhase1(code[label_target]));
}

test "F5: destructuring dynamic reference publishes an exact long-tail label" {
    const source =
        "with (scope) { [target = (0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20)] = source; }";

    var env = try ParserTestEnv.init();
    defer env.deinit();

    const name = try env.rt.internAtom("destructuring-long-ref");
    const target_atom = try env.rt.internAtom("target");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, source);
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try state.beginProgramEmission();
    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    const code = fdPhase1Code(&state.function_def);
    var make_ref_pc: ?usize = null;
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode_id = code[pc];
        if (opcode_id == op.scope_make_ref and
            std.mem.readInt(u32, code[pc + 1 ..][0..4], .little) == target_atom.raw())
        {
            make_ref_pc = pc;
            break;
        }
        const size = engine.bytecode.opcode.sizeOfPhase1(opcode_id);
        try std.testing.expect(size != 0 and pc + size <= code.len);
        pc += size;
    }

    const make_pc = make_ref_pc orelse return error.TestExpectedEqual;
    const label_index = std.mem.readInt(u32, code[make_pc + 5 ..][0..4], .little);
    const label_target: usize = fdLabelOffset(&state.function_def, label_index);
    try std.testing.expect(label_target > make_pc + 11 and label_target < code.len);

    var gap_pc = make_pc + 11;
    var gap_instructions: usize = 0;
    while (gap_pc < label_target) : (gap_instructions += 1) {
        const size = engine.bytecode.opcode.sizeOfPhase1(code[gap_pc]);
        try std.testing.expect(size != 0 and gap_pc + size <= label_target);
        gap_pc += size;
    }
    try std.testing.expectEqual(label_target, gap_pc);
    try std.testing.expect(gap_instructions > 16);

    const put_pc = if (code[label_target] == op.put_ref_value) label_target else label_target + 1;
    try std.testing.expect(put_pc < code.len);
    try std.testing.expectEqual(op.put_ref_value, code[put_pc]);

    var parsed = try compileForTest(
        env.rt,
        source,
        .{ .mode = .script, .filename = "destructuring-long-ref.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expect(countDynEnvProbeRecursive(&parsed, .make_ref) >= 1);
    try std.testing.expect(countOpcodeRecursive(&parsed, qop.put_ref_value) >= 1);
}

test "F5: module-ref var initializer consumes value unless next statement reuses binding" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleRefStatement(&env, "var x = 1; y;");
    defer fn_bc.deinit(env.rt);

    const body_pc = try moduleBodyStart(fn_bc.code);
    try std.testing.expectEqual(op.push_1, fn_bc.code[body_pc]);
    try std.testing.expectEqual(op.put_var_ref0, fn_bc.code[body_pc + 1]);
}

test "F5: module-ref var initializer preserves value for immediate same-name expression" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleRefStatement(&env, "var x = 1; x;");
    defer fn_bc.deinit(env.rt);

    const body_pc = try moduleBodyStart(fn_bc.code);
    try std.testing.expectEqual(op.push_1, fn_bc.code[body_pc]);
    try std.testing.expectEqual(op.set_var_ref0, fn_bc.code[body_pc + 1]);
}

test "F5: let declaration" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "let x;");
    defer fn_bc.deinit(env.rt);

    // Script top-level `let` is a GLOBAL_DECL cell. Construction installs the
    // uninitialized lexical cell; executable code performs only the source
    // initialization through that declaration carrier.
    try std.testing.expectEqual(@as(usize, 1), globalDeclarationClosureCount(&fn_bc));
    try std.testing.expect(globalDeclarationClosureNamed(&fn_bc, env.rt, "x").?.isLexical());
    // QuickJS final bytecode keeps the declaration carrier in closure
    // metadata but emits the source initializer as put_var_init.
    try expectOpcodeSequence(fn_bc.code, &.{ op.undefined, op.put_var_init });
}

test "F5: let declaration with initializer" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "let x = 1;");
    defer fn_bc.deinit(env.rt);

    // The initializer writes the GLOBAL_DECL cell directly; its TDZ state was
    // established during global-declaration construction.
    try std.testing.expectEqual(@as(usize, 1), globalDeclarationClosureCount(&fn_bc));
    try std.testing.expect(globalDeclarationClosureNamed(&fn_bc, env.rt, "x").?.isLexical());
    try expectOpcodeSequence(fn_bc.code, &.{ op.push_1, op.put_var_init });
}

test "F5: const declaration without initializer should fail" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    try std.testing.expectError(error.UnexpectedToken, parseStatement(&env, "const x;"));
}

test "F5: const declaration with initializer" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "const x = 1;");
    defer fn_bc.deinit(env.rt);

    // Const uses the same GLOBAL_DECL initialization shape; immutability is
    // carried by ClosureVar.is_const for later writes.
    try std.testing.expectEqual(@as(usize, 1), globalDeclarationClosureCount(&fn_bc));
    const x_decl = globalDeclarationClosureNamed(&fn_bc, env.rt, "x").?;
    try std.testing.expect(x_decl.isLexical());
    try std.testing.expect(x_decl.isConst());
    try expectOpcodeSequence(fn_bc.code, &.{ op.push_1, op.put_var_init });
}

test "F5: multiple var declarations" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "var x = 1, y = 2;");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 8), fn_bc.code.len);
    try std.testing.expectEqual(@as(usize, 2), globalDeclarationClosureCount(&fn_bc));
    try std.testing.expect(globalDeclarationClosureNamed(&fn_bc, env.rt, "x") != null);
    try std.testing.expect(globalDeclarationClosureNamed(&fn_bc, env.rt, "y") != null);
    try std.testing.expectEqual(op.push_1, fn_bc.code[0]);
    try std.testing.expectEqual(op.put_var, fn_bc.code[1]);
    try std.testing.expectEqual(op.push_2, fn_bc.code[4]);
    try std.testing.expectEqual(op.put_var, fn_bc.code[5]);
}

test "F5: directive prologue with 'use strict'" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "function f(){ \"use strict\"; x; }");
    defer fn_bc.deinit(env.rt);

    const child = findFunctionConstantNamed(&fn_bc, env.rt, "f") orelse return error.TestExpectedEqual;
    try std.testing.expect(child.isStrictMode());
    try expectOpcode(child.byteCode(), op.get_var);
}

test "M3.1 F4: strict object setter rejects eval and arguments parameters" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    try std.testing.expectError(error.UnexpectedToken, parseStatementWithTopLevelChildren(&env, "function f(){ \"use strict\"; var obj = { set x(eval) {} }; }"));
    try std.testing.expectError(error.UnexpectedToken, parseStatementWithTopLevelChildren(&env, "function f(){ \"use strict\"; var obj = { set x(arguments) {} }; }"));
}

test "F5: directive prologue with multiple directives" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "function f(){ \"use strict\"; \"other directive\"; x; }");
    defer fn_bc.deinit(env.rt);

    const child = findFunctionConstantNamed(&fn_bc, env.rt, "f") orelse return error.TestExpectedEqual;
    try std.testing.expect(child.isStrictMode());
    try expectOpcode(child.byteCode(), op.get_var);
}

test "F5: directive prologue with ASI" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "function f(){ \"use strict\"\n x; }");
    defer fn_bc.deinit(env.rt);

    const child = findFunctionConstantNamed(&fn_bc, env.rt, "f") orelse return error.TestExpectedEqual;
    try std.testing.expect(child.isStrictMode());
    try expectOpcode(child.byteCode(), op.get_var);
}

// ---- F6 function parsing tests -----------------------------------------

test "F6: simple function declaration" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "function foo() {}");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try expectAtomName(&env, child.func_name, "foo");
    try std.testing.expectEqual(function_def_mod.FunctionKind.normal, child.functionKind());
    try std.testing.expect(child.hasPrototype());
    try std.testing.expectEqual(@as(usize, 0), child.argVarDefs().len);
    try expectOpcode(child.byteCode(), op.return_undef);
}

test "F6: line_num before explicit return does not add implicit return" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var fn_bc = try parseStatementWithTopLevelChildren(&env,
        \\function foo() {
        \\  return 1;
        \\}
    );
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(child.byteCode(), op.@"return"));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(child.byteCode(), op.return_undef));
}

test "F6: function declaration with parameters" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "function foo(x, y) {}");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try expectAtomName(&env, child.func_name, "foo");
    try std.testing.expectEqual(function_def_mod.FunctionKind.normal, child.functionKind());
    try std.testing.expectEqual(@as(usize, 2), child.argVarDefs().len);
    try expectAtomName(&env, child.argVarDefs()[0].var_name, "x");
    try expectAtomName(&env, child.argVarDefs()[1].var_name, "y");
    try expectOpcode(child.byteCode(), op.return_undef);
}

test "F6: var redeclaration of parameter keeps closure bound to arg" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "function outer(l1){ var l1; function get(){ return l1; } }");
    defer fn_bc.deinit(env.rt);

    const outer = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expect(functionBytecodeHasClosure(env.rt, outer, "l1", .arg));
}

test "F6: function declaration with rest parameter" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "function foo(...args) {}");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try expectAtomName(&env, child.func_name, "foo");
    try std.testing.expectEqual(function_def_mod.FunctionKind.normal, child.functionKind());
    try std.testing.expectEqual(@as(usize, 1), child.argVarDefs().len);
    try expectAtomName(&env, child.argVarDefs()[0].var_name, "args");
    try expectOpcode(child.byteCode(), op.rest);
    try expectOpcode(child.byteCode(), op.return_undef);
}

test "F6: arrow function with block body" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExprWithTopLevelChildren(&env, "() => {}");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.normal, child.functionKind());
    try std.testing.expect(!child.hasPrototype());
    try std.testing.expectEqual(@as(usize, 0), child.argVarDefs().len);
    try expectOpcode(child.byteCode(), op.return_undef);
}

test "F6: arrow function with expression body" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExprWithTopLevelChildren(&env, "() => 42");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.normal, child.functionKind());
    try std.testing.expect(!child.hasPrototype());
    try std.testing.expectEqual(@as(usize, 0), child.argVarDefs().len);
    try expectOpcode(child.byteCode(), op.push_i8);
    try expectOpcode(child.byteCode(), op.@"return");
}

test "F6: arrow function with single parameter" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExprWithTopLevelChildren(&env, "x => x");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.normal, child.functionKind());
    try std.testing.expect(!child.hasPrototype());
    try std.testing.expectEqual(@as(usize, 1), child.argVarDefs().len);
    try expectAtomName(&env, child.argVarDefs()[0].var_name, "x");
    try expectOpcode(child.byteCode(), op.get_arg0);
    try expectOpcode(child.byteCode(), op.@"return");
}

test "F6: identifier arrow lookahead preserves trivia and line terminators" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const valid_sources = [_][]const u8{
        "x /* same line */ => x",
        "x\xC2\xA0=> x",
        "x /* \xCF\x80 */ => x",
    };
    for (valid_sources) |source| {
        var fn_bc = try parseExprWithTopLevelChildren(&env, source);
        defer fn_bc.deinit(env.rt);
        const child = try expectFunctionConstant(&fn_bc, 0);
        try std.testing.expectEqual(@as(usize, 1), child.argVarDefs().len);
        try expectAtomName(&env, child.argVarDefs()[0].var_name, "x");
    }

    const lookahead_cases = .{
        .{ "x /* same line */ => x", @as(?bool, true) },
        .{ "x\xC2\xA0=> x", @as(?bool, true) },
        .{ "x\n=> x", @as(?bool, false) },
        .{ "x /* line\n break */ => x", @as(?bool, false) },
        // Non-ASCII inside a block comment deliberately selects the full
        // lexer, which distinguishes ordinary Unicode from LS/PS.
        .{ "x /* \xCF\x80 */ => x", @as(?bool, null) },
        .{ "x /* \xE2\x80\xA8 */ => x", @as(?bool, null) },
    };
    inline for (lookahead_cases) |case| {
        var lx = QjsLexer.init(std.testing.allocator, env.rt.atoms, case[0]);
        defer lx.deinit();
        var ident = try lx.next();
        defer lx.freeToken(&ident);
        try std.testing.expectEqual(t.Kind.ident, ident.kind);
        try std.testing.expectEqual(case[1], lx.simpleNextIsArrowNoLineTerminator());
    }

    const invalid_sources = [_][]const u8{
        "const f = x\n=> x;",
        "const f = x /* line\n break */ => x;",
        "const f = x /* \xE2\x80\xA8 */ => x;",
    };
    for (invalid_sources) |source| {
        var parsed = try compileForTest(env.rt, source, .{ .mode = .script, .filename = "arrow-lookahead-line.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
    }
}

test "F6: parenthesized arrow lookahead skips only context-free source" {
    var env = try TestEnv.init();
    defer env.deinit();

    const fast_cases = .{
        .{ "(a, (b + c)) => a", true },
        .{ "(a = ')', /* ) */ b) => b", true },
        .{ "(a // )\n) => a", true },
        .{ "(a / b) => a", true },
        .{ "(a = /\\)/) => a", true },
        .{ "(a = '\xCF\x80)') => a", true },
        .{ "(function(){ return /\\)/.test(')'); })()", false },
        .{ "(a + (b)) * c", false },
        .{ "(a)\n=> a", false },
    };
    inline for (fast_cases) |case| {
        var lx = QjsLexer.init(std.testing.allocator, env.rt.atoms, case[0]);
        defer lx.deinit();
        var open = try lx.next();
        defer lx.freeToken(&open);
        try std.testing.expectEqual(t.Kind.lparen, open.kind);
        try std.testing.expectEqual(@as(?bool, case[1]), lx.simpleCurrentParenIsArrowHead());
    }

    const fallback_cases = [_][]const u8{
        "(`/\\)/`) => 1",
        "(a\\u0062) => a",
        "(\xCF\x80) => 1",
    };
    for (fallback_cases) |source| {
        var lx = QjsLexer.init(std.testing.allocator, env.rt.atoms, source);
        defer lx.deinit();
        var open = try lx.next();
        defer lx.freeToken(&open);
        try std.testing.expectEqual(t.Kind.lparen, open.kind);
        try std.testing.expectEqual(@as(?bool, null), lx.simpleCurrentParenIsArrowHead());
    }

    const valid_sources = [_][]const u8{
        "const f = (a, b = ')') => a + b;",
        "const f = (a /* ) */, b) => a + b;",
        "const x = (a + (b * c));",
        // Both the borrowed scan and the full-lexer fallback feed this parser.
        "const f = (a = /\\)/) => a;",
        "const f = (a = '\xCF\x80)') => a;",
        "const f = (a = `)`) => a;",
        "const f = (a = `x${1}`) => a;",
        "const f = async (a = `x${1}`) => a;",
        "const f = (a = `${`x${1}`}`): string => a;",
        "let target; ({ [`k${1}`]: target } = {});",
        "const o = { m(x) { if (x) /[})]/.test(x); return (x + 2) / 3; } };",
        "const f = (\xCF\x80) => \xCF\x80;",
        // The borrowed pattern-topology scan must distinguish plain `=` from
        // equality tokens after an object/array literal.
        "({} == undefined);",
        "({valueOf: function() { return 1; }} == true);",
        "([] === 0n);",
    };
    for (valid_sources) |source| {
        var parsed = try compileForTest(env.rt, source, .{ .mode = .script, .filename = "paren-arrow-lookahead.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
    }

    const invalid_heads = .{
        .{ "({m(){}} = {});", 4, "expected ',', got '('" },
        .{ "({\"m\"(){}} = {});", 6, "expected binding shorthand, got '('" },
        .{ "(function(){}) => 0;", 2, "expected binding name or binding pattern, got function" },
    };
    inline for (invalid_heads) |case| {
        var parsed = try compileForTest(env.rt, case[0], .{ .mode = .script, .filename = "invalid-head.js" });
        defer parsed.deinit();
        const diagnostic = parsed.syntax_error orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(u32, case[1]), diagnostic.position.column);
        try std.testing.expectEqualStrings(case[2], diagnostic.message);
    }
}

test "F6: assignment-entry arrow dispatch preserves primary-expression boundaries" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const valid_sources = [_][]const u8{
        "new (x => x);",
        "const nested = (((x => x)));",
        "const single = async x => x; const paren = async (x) => x;",
        "const pattern = async ({ x, y: [z] }) => x + z; ({ x } = { x: 1 });",
        "const call = ((x) => x)(1); const member = ((x) => x).name;",
        "const sloppyYield = yield => yield; const sloppyAwait = await => await;",
    };
    for (valid_sources) |source| {
        var parsed = try parser.compile(env.compileContext(), source, .{ .filename = "arrow-assignment-entry.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
        try std.testing.expect(parsed.hasFeature(.arrow));
    }

    const invalid_sources = [_][]const u8{
        "new x => x;",
        "async\n(x) => x;",
        "const f = (x)\n=> x;",
        "function* g() { yield => 1; }",
        "async function f() { await => 1; }",
        "const f = \\u0069f => 1;",
    };
    for (invalid_sources) |source| {
        var parsed = try parser.compile(env.compileContext(), source, .{ .filename = "arrow-assignment-entry-negative.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
    }
}

test "F6: arrow function with multiple parameters" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExprWithTopLevelChildren(&env, "(x, y) => x + y");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.normal, child.functionKind());
    try std.testing.expect(!child.hasPrototype());
    try std.testing.expectEqual(@as(usize, 2), child.argVarDefs().len);
    try expectAtomName(&env, child.argVarDefs()[0].var_name, "x");
    try expectAtomName(&env, child.argVarDefs()[1].var_name, "y");
    try expectOpcode(child.byteCode(), op.get_arg0);
    try expectOpcode(child.byteCode(), op.get_arg1);
    try expectOpcode(child.byteCode(), op.add);
    try expectOpcode(child.byteCode(), op.@"return");
}

test "F6: arrow function with rest parameter" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExprWithTopLevelChildren(&env, "(...args) => args");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.normal, child.functionKind());
    try std.testing.expect(!child.hasPrototype());
    try std.testing.expectEqual(@as(usize, 1), child.argVarDefs().len);
    try expectAtomName(&env, child.argVarDefs()[0].var_name, "args");
    try expectOpcode(child.byteCode(), op.rest);
    try expectOpcode(child.byteCode(), op.@"return");
}

test "F6: function with object destructuring parameter" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "function foo({a, b}) {}");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try expectAtomName(&env, child.func_name, "foo");
    try std.testing.expectEqual(@as(u16, 1), child.arg_count);
    try std.testing.expectEqual(@as(u16, 2), child.var_count);
    try expectOpcode(child.byteCode(), op.get_field);
    try expectOpcode(child.byteCode(), op.return_undef);
}

test "F6: function with array destructuring parameter" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "function foo([a, b]) {}");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try expectAtomName(&env, child.func_name, "foo");
    try std.testing.expectEqual(@as(u16, 1), child.arg_count);
    try std.testing.expectEqual(@as(u16, 2), child.var_count);
    try expectOpcode(child.byteCode(), op.for_of_start);
    try expectOpcode(child.byteCode(), op.return_undef);
}

test "F6: arrow function with object destructuring parameter" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExprWithTopLevelChildren(&env, "({a, b}) => a");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.normal, child.functionKind());
    try std.testing.expect(!child.hasPrototype());
    try std.testing.expectEqual(@as(u16, 1), child.arg_count);
    try std.testing.expectEqual(@as(u16, 2), child.var_count);
    try expectOpcode(child.byteCode(), op.get_field);
    try expectOpcode(child.byteCode(), op.@"return");
}

test "F6: arrow function with array destructuring parameter" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExprWithTopLevelChildren(&env, "([a, b]) => a");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.normal, child.functionKind());
    try std.testing.expect(!child.hasPrototype());
    try std.testing.expectEqual(@as(u16, 1), child.arg_count);
    try std.testing.expectEqual(@as(u16, 2), child.var_count);
    try expectOpcode(child.byteCode(), op.for_of_start);
    try expectOpcode(child.byteCode(), op.@"return");
}

test "F6: direct shorthand destructuring bindings use get_field2" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "function foo(source) { let { a, b } = source; }");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(@as(usize, 2), countOpcode(child.byteCode(), op.get_field2));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(child.byteCode(), op.get_field));
}

// ---- F7 Class parsing tests ----

test "F7: class with constructor" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { constructor(x) { this.x = x; } }");
    defer fn_bc.deinit(env.rt);

    const ctor = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expect(!ctor.isDerivedClassConstructor());
    try std.testing.expectEqual(@as(usize, 1), countOpcode(ctor.byteCode(), op.check_ctor));
    try std.testing.expect(firstOpcodeOffset(ctor.byteCode(), op.check_ctor).? <
        firstOpcodeOffset(ctor.byteCode(), op.put_field).?);
    try std.testing.expectEqual(@as(usize, 1), ctor.argVarDefs().len);
    try expectAtomName(&env, ctor.argVarDefs()[0].var_name, "x");
    try expectOpcode(fn_bc.code, op.define_class);
    try expectOpcode(ctor.byteCode(), op.put_field);
}

test "F7: default class constructors use canonical entry gates" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var base = try parseStatementWithTopLevelChildren(&env, "class Base {}");
    defer base.deinit(env.rt);
    const base_ctor = try expectFunctionConstant(&base, 0);
    try std.testing.expect(!base_ctor.isDerivedClassConstructor());
    try std.testing.expectEqual(@as(usize, 1), countOpcode(base_ctor.byteCode(), op.check_ctor));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(base_ctor.byteCode(), op.init_ctor));

    var derived = try parseStatementWithTopLevelChildren(&env, "class Derived extends Object {}");
    defer derived.deinit(env.rt);
    const derived_ctor = try expectFunctionConstant(&derived, 0);
    try std.testing.expect(derived_ctor.isDerivedClassConstructor());
    try std.testing.expectEqual(@as(usize, 0), countOpcode(derived_ctor.byteCode(), op.check_ctor));
    try expectOpcode(derived_ctor.byteCode(), op.init_ctor);
}

test "F7: static field initializer is a synthetic child called with the class receiver" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { static x = 1; }");
    defer fn_bc.deinit(env.rt);

    // Pinned QuickJS 2026-06-04 (`quickjs.c`,
    // `quickjs.c`) emits the field definition in a synthetic
    // method, then invokes it from the class tail as:
    //   dup ; fclosure ; set_home_object ; call_method 0 ; drop
    // The enclosing function must not carry inline static-field bytecode.
    try std.testing.expectEqual(@as(usize, 0), countOpcode(fn_bc.code, op.define_field));

    var static_init: ?*const engine.bytecode.FunctionBytecode = null;
    for (rootConstants(&fn_bc)) |value| {
        const child = functionBytecodeFromValue(value) orelse continue;
        if (countOpcode(child.byteCode(), op.define_field) != 0) {
            try std.testing.expect(static_init == null);
            static_init = child;
        }
    }
    const init = static_init orelse return error.TestExpectedEqual;
    try std.testing.expect(varDefNamed(init, env.rt, "this") != null);
    try std.testing.expect(!init.argumentsAllowed());
    try std.testing.expect(
        countOpcode(init.byteCode(), op.push_this) +
            countOpcode(init.byteCode(), op.push_this_put_loc0) >
            0,
    );

    var saw_immediate_receiver_call = false;
    var pc: usize = 0;
    while (pc < fn_bc.code.len) {
        const first = fn_bc.code[pc];
        const first_size = engine.bytecode.opcode.sizeOf(first);
        if (first_size == 0 or pc + first_size > fn_bc.code.len) return error.TestExpectedEqual;
        if (first == op.dup and pc + first_size < fn_bc.code.len) {
            const closure_pc = pc + first_size;
            const closure_op = fn_bc.code[closure_pc];
            if (closure_op == op.fclosure or closure_op == op.fclosure8) {
                const closure_size = engine.bytecode.opcode.sizeOf(closure_op);
                const home_pc = closure_pc + closure_size;
                if (home_pc < fn_bc.code.len and fn_bc.code[home_pc] == op.set_home_object) {
                    const call_pc = home_pc + engine.bytecode.opcode.sizeOf(op.set_home_object);
                    if (call_pc < fn_bc.code.len and fn_bc.code[call_pc] == op.call_method) {
                        saw_immediate_receiver_call = readU16AtOpcode(fn_bc.code, call_pc) == 0;
                    }
                }
            }
        }
        pc += first_size;
    }
    try std.testing.expect(saw_immediate_receiver_call);
}

test "F7: static field direct eval uses the synthetic child lexical scope" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { static x = eval(\"this\"); }");
    defer fn_bc.deinit(env.rt);

    // Pinned QuickJS emits `eval 1,1` in the synthetic static initializer:
    // the ordinary finalized scope-chain head carries the receiver/new.target/
    // home-object bindings. It has no zjs-only high-bit side-channel.

    var saw_eval = false;
    for (rootConstants(&fn_bc)) |value| {
        const child = functionBytecodeFromValue(value) orelse continue;
        var pc: usize = 0;
        while (pc < child.byteCode().len) {
            const opcode_id = child.byteCode()[pc];
            const size = engine.bytecode.opcode.sizeOf(opcode_id);
            if (size == 0 or pc + size > child.byteCode().len) return error.TestExpectedEqual;
            if (opcode_id == op.eval) {
                const eval_scope = std.mem.readInt(u16, child.byteCode()[pc + 3 ..][0..2], .little);
                const legacy_initializer_flag = @as(u16, 1) << 15;
                try std.testing.expectEqual(@as(u16, 0), eval_scope & legacy_initializer_flag);
                saw_eval = true;
            }
            pc += size;
        }
    }
    try std.testing.expect(saw_eval);
}

test "F7: computed static fields and blocks share one ordered synthetic initializer" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(
        &env,
        "class C extends B { static #p; static [\"x\"] = 1; static { eval(\"this.#p\"); this.y = super.z; } static q; }",
    );
    defer fn_bc.deinit(env.rt);

    // QuickJS appends static
    // fields and nested static-block closures to one method-like initializer
    // in source order. The nested block captures that initializer's lexical
    // `this` and `home_object`; neither operation is emitted in the class tail.
    try std.testing.expectEqual(@as(usize, 0), countOpcode(fn_bc.code, op.define_array_el));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(fn_bc.code, op.define_field));

    var static_init: ?*const engine.bytecode.FunctionBytecode = null;
    for (rootConstants(&fn_bc)) |value| {
        const child = functionBytecodeFromValue(value) orelse continue;
        if (countOpcode(child.byteCode(), op.define_array_el) != 0) {
            try std.testing.expect(static_init == null);
            static_init = child;
        }
    }
    const init = static_init orelse return error.TestExpectedEqual;
    try std.testing.expect(varDefNamed(init, env.rt, "this") != null);
    try std.testing.expect(!init.argumentsAllowed());

    var computed_field_pc: ?usize = null;
    var static_block_call_pc: ?usize = null;
    var named_field_pc: ?usize = null;
    var pc: usize = 0;
    while (pc < init.byteCode().len) {
        const opcode_id = init.byteCode()[pc];
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        if (size == 0 or pc + size > init.byteCode().len) return error.TestExpectedEqual;
        switch (opcode_id) {
            op.define_array_el => computed_field_pc = computed_field_pc orelse pc,
            op.call_method => static_block_call_pc = static_block_call_pc orelse pc,
            op.define_field => named_field_pc = named_field_pc orelse pc,
            else => {},
        }
        pc += size;
    }
    try std.testing.expect(computed_field_pc != null);
    try std.testing.expect(static_block_call_pc != null);
    try std.testing.expect(named_field_pc != null);
    try std.testing.expect(computed_field_pc.? < static_block_call_pc.?);
    try std.testing.expect(static_block_call_pc.? < named_field_pc.?);

    var static_block: ?*const engine.bytecode.FunctionBytecode = null;
    for (init.cpoolSlice()) |value| {
        const child = functionBytecodeFromValue(value) orelse continue;
        try std.testing.expect(static_block == null);
        static_block = child;
    }
    const block = static_block orelse return error.TestExpectedEqual;
    var captured_this = false;
    var captured_home_object = false;
    for (block.closureVar()) |capture| {
        captured_this = captured_this or capture.var_name == core.atom.ids.this_;
        captured_home_object = captured_home_object or capture.var_name == core.atom.ids.home_object;
    }
    try std.testing.expect(captured_this);
    try std.testing.expect(captured_home_object);
    var exposes_private_p_to_direct_eval = false;
    for (block.closureVar()) |capture| {
        exposes_private_p_to_direct_eval = exposes_private_p_to_direct_eval or
            (capture.varKind() == .private_field and
                std.mem.eql(u8, env.rt.atoms.name(capture.var_name) orelse "", "#p"));
    }
    try std.testing.expect(exposes_private_p_to_direct_eval);
    try std.testing.expectEqual(@as(usize, 0), countOpcode(block.byteCode(), op.push_this));
}

test "F7: class with getter" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { get x() { return this._x; } }");
    defer fn_bc.deinit(env.rt);

    const getter = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.normal, getter.functionKind());
    try std.testing.expectEqual(@as(usize, 0), getter.argVarDefs().len);
    try expectOpcode(fn_bc.code, op.define_class);
    try expectOpcode(fn_bc.code, op.define_method);
    try expectOpcode(getter.byteCode(), op.get_field);
    try expectOpcode(getter.byteCode(), op.@"return");
}

test "F7: class with setter" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { set x(value) { this._x = value; } }");
    defer fn_bc.deinit(env.rt);

    const setter = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.normal, setter.functionKind());
    try std.testing.expectEqual(@as(usize, 1), setter.argVarDefs().len);
    try expectAtomName(&env, setter.argVarDefs()[0].var_name, "value");
    try expectOpcode(fn_bc.code, op.define_class);
    try expectOpcode(fn_bc.code, op.define_method);
    try expectOpcode(setter.byteCode(), op.put_field);
}

test "F7: class field ASI before generator method" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var get_field = try parseStatementWithTopLevelChildren(&env,
        \\class A {
        \\  get
        \\  *a() {}
        \\}
    );
    defer get_field.deinit(env.rt);

    var set_field = try parseStatementWithTopLevelChildren(&env,
        \\class A {
        \\  static set
        \\  *a() {}
        \\}
    );
    defer set_field.deinit(env.rt);

    try expectOpcode(get_field.code, op.define_class);
    try expectOpcode(get_field.code, op.define_method);
    try expectOpcodeRecursive(&get_field, op.define_field);
    try expectOpcode(get_field.code, op.set_home_object);

    try expectOpcode(set_field.code, op.define_class);
    // `static set` is a public static field terminated by ASI. Its definition
    // belongs to the synthetic static-initializer child, not the class tail.
    try std.testing.expectEqual(@as(usize, 0), countOpcode(set_field.code, op.define_field));
    try expectOpcodeRecursive(&set_field, op.define_field);
    try expectOpcode(set_field.code, op.define_method);

    try std.testing.expectError(error.UnexpectedToken, parseStatement(&env, "class A { get *a() {} }"));
}

test "F7: super keyword in class method" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { m() { super.x(); } }");
    defer fn_bc.deinit(env.rt);

    try expectOpcode(fn_bc.code, op.define_class);
    try expectOpcode(fn_bc.code, op.define_method);
    try expectOpcodeRecursive(&fn_bc, op.get_super);
    try expectOpcodeRecursive(&fn_bc, op.call_method);
}

test "F7: super property access" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { m() { return super.x; } }");
    defer fn_bc.deinit(env.rt);

    try expectOpcode(fn_bc.code, op.define_class);
    try expectOpcode(fn_bc.code, op.define_method);
    try expectOpcodeRecursive(&fn_bc, op.get_super_value);
    try expectOpcodeRecursive(&fn_bc, op.@"return");
}

test "F7: super() constructor call" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C extends B { constructor(x) { super(x); } }");
    defer fn_bc.deinit(env.rt);

    const ctor = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expect(ctor.isDerivedClassConstructor());
    try std.testing.expectEqual(@as(usize, 1), countOpcode(ctor.byteCode(), op.check_ctor));
    try std.testing.expect(firstOpcodeOffset(ctor.byteCode(), op.check_ctor).? <
        firstOpcodeOffset(ctor.byteCode(), op.get_super).?);
    try expectOpcode(fn_bc.code, op.define_class);
    try expectOpcode(fn_bc.code, op.get_var);
    try expectOpcode(ctor.byteCode(), op.get_super);
    try expectOpcode(ctor.byteCode(), op.call_method);
}

test "F7: explicit derived this uses local check and return fallback uses caller check" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C extends B { constructor() { super(); return this; } }");
    defer fn_bc.deinit(env.rt);

    const ctor = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expect(ctor.isDerivedClassConstructor());
    try expectOpcode(ctor.byteCode(), op.put_loc_check_init);
    try expectOpcode(ctor.byteCode(), op.get_loc_check);
    try expectOpcode(ctor.byteCode(), op.get_loc_checkthis);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(ctor.byteCode(), op.@"return"));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(ctor.byteCode(), op.return_undef));
}

test "F7: super() rejected in base constructor" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    try std.testing.expectError(error.UnexpectedToken, parseStatement(&env, "class C { constructor(x) { super(x); } }"));
}

test "F9: yield expression" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "function* g() { yield 42; }");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try expectAtomName(&env, child.func_name, "g");
    try std.testing.expectEqual(function_def_mod.FunctionKind.generator, child.functionKind());
    try expectOpcode(child.byteCode(), op.yield);
    try expectOpcode(child.byteCode(), op.return_async);
}

test "W5: generator parameter boundary emits initial_yield in scripts and modules" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var script = try parseStatementWithTopLevelChildren(
        &env,
        "function f(x = function* () { yield 1; }) { return x; }",
    );
    defer script.deinit(env.rt);

    const outer = try expectFunctionConstant(&script, 0);
    const nested_generator = try expectFunctionConstant(outer, 0);
    const nested_code = nested_generator.byteCode();
    try std.testing.expect(nested_code.len >= 3);
    try std.testing.expectEqualSlices(u8, &.{
        op.initial_yield,
        op.push_1,
        op.yield,
    }, nested_code[0..3]);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(nested_code, op.initial_yield));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(nested_code, op.push_false));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(nested_code, op.push_true));

    var module = try parseModuleStatement(&env, "export function* g(x = 1) { yield x; }");
    defer module.deinit(env.rt);

    const module_generator = try expectFunctionConstant(&module, 0);
    const module_code = module_generator.byteCode();
    const initial_yield_offset = firstOpcodeOffset(module_code, op.initial_yield).?;
    const body_yield_offset = firstOpcodeOffset(module_code, op.yield).?;
    try std.testing.expect(initial_yield_offset > 0);
    try std.testing.expect(initial_yield_offset < body_yield_offset);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(module_code, op.initial_yield));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(module_code, op.push_false));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(module_code, op.push_true));
}

test "F9: yield* expression" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "function* g() { yield* iterable; }");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try expectAtomName(&env, child.func_name, "g");
    try std.testing.expectEqual(function_def_mod.FunctionKind.generator, child.functionKind());
    try expectOpcode(child.byteCode(), op.for_of_start);
    try expectOpcode(child.byteCode(), op.iterator_next);
    try expectOpcode(child.byteCode(), op.yield_star);
    try expectOpcode(child.byteCode(), op.return_async);
}

test "F8: export default statement" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "export default 42;");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 0, 0, 1, 0, 0);
    try expectModuleExport(&env, record, 0, "default", "*default*");
}

test "F8: export named statement" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleRefStatement(&env, "let x, y; export { x, y };");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 0, 0, 2, 0, 0);
    try expectModuleExport(&env, record, 0, "x", "x");
    try expectModuleExport(&env, record, 1, "y", "y");
}

test "F7: private bound names shadow by name and unwind on truncate" {
    const PrivateBoundNames = @FieldType(ParseState, "class_private_bound_names");
    const account = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer account.destroy();
    var atoms = atom.AtomTable.init(account);
    defer atoms.deinit();
    var names: PrivateBoundNames = .{};
    defer names.deinit(std.testing.allocator);

    const bare_x = try atoms.internString("x");
    const hash_x = try atoms.internString("#x");
    const outer_x = try atoms.newSymbol("#x", .private);
    const outer_y = try atoms.newSymbol("#y", .private);
    const inner_x = try atoms.newSymbol("#x", .private);

    try names.push(std.testing.allocator, &atoms, outer_x);
    try names.push(std.testing.allocator, &atoms, outer_y);
    const inner_start = names.len();
    try names.push(std.testing.allocator, &atoms, inner_x);

    // Either spelling resolves to the newest entry; a bound start past the
    // name's newest entry hides the shadowed outer ones.
    try std.testing.expectEqual(inner_x, names.find(&atoms, bare_x, 0).?);
    try std.testing.expectEqual(inner_x, names.find(&atoms, hash_x, inner_start).?);
    try std.testing.expectEqual(outer_y, names.find(&atoms, outer_y, 0).?);
    try std.testing.expectEqual(@as(?atom.Atom, null), names.find(&atoms, outer_y, inner_start));
    try std.testing.expect(names.isBound(&atoms, inner_x));
    try std.testing.expect(!names.isBound(&atoms, outer_x));

    names.truncate(&atoms, inner_start);
    try std.testing.expectEqual(outer_x, names.find(&atoms, hash_x, 0).?);
    try std.testing.expect(names.isBound(&atoms, outer_x));
    names.truncate(&atoms, 0);
    try std.testing.expectEqual(@as(?atom.Atom, null), names.find(&atoms, bare_x, 0));
    try std.testing.expectEqual(@as(u32, 0), names.latest.count());
}

test "F7: private field in class" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { #x; }");
    defer fn_bc.deinit(env.rt);

    try expectOpcode(fn_bc.code, op.define_class);
    try expectOpcodeRecursive(&fn_bc, op.private_symbol);
    try expectOpcodeRecursive(&fn_bc, op.define_private_field);
}

test "assignment inferred class name is embedded before static initialization" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var assignment = try compileForTest(
        env.rt,
        "let C; C = class { static { globalThis.assignmentSeen = this.name; } };",
        .{ .mode = .script, .filename = "anonymous-class-assignment.js" },
    );
    defer assignment.deinit();
    try std.testing.expectEqual(
        @as(usize, 1),
        countDefineClassNamedRecursive(&assignment, env.rt, op.define_class, "C"),
    );
}

test "computed property class name is embedded before static initialization" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var computed_property = try compileForTest(
        env.rt,
        "let holder = { ['computed']: class { static { globalThis.computedSeen = this.name; } } };",
        .{ .mode = .script, .filename = "anonymous-class-computed-property.js" },
    );
    defer computed_property.deinit();
    try std.testing.expectEqual(
        @as(usize, 1),
        countDefineClassNamedRecursive(&computed_property, env.rt, op.define_class_computed, ""),
    );
}

test "class field inferred names are embedded before static initialization" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var class_fields = try compileForTest(
        env.rt,
        "class Outer { instance = class { static { globalThis.instanceSeen = this.name; } }; static field = class { static { globalThis.staticSeen = this.name; } }; }",
        .{ .mode = .script, .filename = "anonymous-class-fields.js" },
    );
    defer class_fields.deinit();
    try std.testing.expectEqual(
        @as(usize, 2),
        countDefineClassNamedRecursive(&class_fields, env.rt, op.define_class, "field") +
            countDefineClassNamedRecursive(&class_fields, env.rt, op.define_class, "instance"),
    );
}

test "comma expression does not infer an anonymous class name" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var function = try compileForTest(
        env.rt,
        "let C = (0, class { static { globalThis.commaSeen = this.name; } });",
        .{ .mode = .script, .filename = "anonymous-class-comma.js" },
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        countDefineClassNamedRecursive(&function, env.rt, op.define_class, ""),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        countDefineClassNamedRecursive(&function, env.rt, op.define_class, "C"),
    );
}

test "inferred function names do not become named-expression self bindings" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    var function = try compileForTest(
        env.rt,
        "let inferred = function () { return inferred; }; let explicit = function Inner() { return Inner; };",
        .{ .mode = .script, .filename = "function-inferred-self-binding.js" },
    );

    const inferred = findFunctionConstantNamed(&function, env.rt, "") orelse return error.TestExpectedEqual;
    const explicit = findFunctionConstantNamed(&function, env.rt, "Inner") orelse return error.TestExpectedEqual;
    try std.testing.expect(varDefNamed(inferred, env.rt, "inferred") == null);
    const self_binding = varDefNamed(explicit, env.rt, "Inner") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(function_def.VarKind.function_name, self_binding.varKind());
}

test "W1d: finalized private operations have no raw private atom operands" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\class Outer {
        \\  #field = 1;
        \\  publicField = 2;
        \\  #method() { return this.#field; }
        \\  get #accessor() { return this.#field; }
        \\  set #accessor(value) { this.#field = value; }
        \\  publicMethod(other, value) {
        \\    const read = this.#field;
        \\    this.#field = value;
        \\    const present = #field in other;
        \\    return class Inner {
        \\      #nested = read;
        \\      publicNested = present;
        \\      getNested() { return this.#nested; }
        \\    };
        \\  }
        \\}
    ,
        .{ .mode = .script, .filename = "private-operation-operands.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const Audit = struct {
        private_symbol: usize = 0,
        get_private_field: usize = 0,
        put_private_field: usize = 0,
        private_in: usize = 0,
        define_private_field: usize = 0,
        define_field: usize = 0,
        define_method: usize = 0,

        fn scanCode(self: *@This(), runtime: *core.JSRuntime, code: []const u8) !void {
            var pc: usize = 0;
            while (pc < code.len) {
                const opcode_id = code[pc];
                const size = engine.bytecode.opcode.sizeOf(opcode_id);
                try std.testing.expect(size != 0 and pc + size <= code.len);
                const format = engine.bytecode.opcode.formatOf(opcode_id);

                switch (opcode_id) {
                    op.private_symbol => self.private_symbol += 1,
                    op.get_private_field => self.get_private_field += 1,
                    op.put_private_field => self.put_private_field += 1,
                    op.private_in => self.private_in += 1,
                    op.define_private_field => self.define_private_field += 1,
                    op.define_field => self.define_field += 1,
                    op.define_method => self.define_method += 1,
                    else => {},
                }
                switch (opcode_id) {
                    op.get_private_field,
                    op.put_private_field,
                    op.private_in,
                    op.define_private_field,
                    => {
                        try std.testing.expectEqual(@as(u8, 1), size);
                        try std.testing.expect(format == .none);
                    },
                    else => {},
                }

                const atom_id: ?core.Atom = switch (format) {
                    .atom,
                    .atom_u8,
                    .atom_cache_u8,
                    .atom_u16,
                    .atom_label_u8,
                    .atom_label_u16,
                    => core.Atom.fromRaw(std.mem.readInt(u32, code[pc + 1 ..][0..4], .little)),
                    else => null,
                };
                if (atom_id) |raw_atom| {
                    if (runtime.atoms.kind(raw_atom) == .private) {
                        try std.testing.expect(
                            opcode_id == op.private_symbol or
                                opcode_id == op.set_name or
                                opcode_id == op.throw_error,
                        );
                    }
                    if (opcode_id == op.define_field or opcode_id == op.define_method) {
                        try std.testing.expect(runtime.atoms.kind(raw_atom) != .private);
                    }
                }
                pc += size;
            }
        }

        fn scanFunction(self: *@This(), runtime: *core.JSRuntime, function: *const engine.bytecode.FunctionBytecode) !void {
            try self.scanCode(runtime, function.byteCode());
            for (function.cpoolSlice()) |value| {
                const child = functionBytecodeFromValue(value) orelse continue;
                try self.scanFunction(runtime, child);
            }
        }
    };

    var audit = Audit{};
    try audit.scanCode(rt, parsed.byteCode());
    for (parsed.constants()) |value| {
        const child = functionBytecodeFromValue(value) orelse continue;
        try audit.scanFunction(rt, child);
    }
    try std.testing.expect(audit.private_symbol > 0);
    try std.testing.expect(audit.get_private_field > 0);
    try std.testing.expect(audit.put_private_field > 0);
    try std.testing.expect(audit.private_in > 0);
    try std.testing.expect(audit.define_private_field > 0);
    try std.testing.expect(audit.define_field > 0);
    try std.testing.expect(audit.define_method > 0);
}

test "F7: private method in class" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { #m() {} }");
    defer fn_bc.deinit(env.rt);

    try expectOpcode(fn_bc.code, op.define_class);
    try expectOpcodeRecursive(&fn_bc, op.set_home_object);
    try expectOpcodeRecursive(&fn_bc, op.add_brand);
}

test "F7: private getter in class" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { get #x() { return this._x; } }");
    defer fn_bc.deinit(env.rt);

    try expectOpcode(fn_bc.code, op.define_class);
    try expectOpcodeRecursive(&fn_bc, op.set_home_object);
    try expectOpcodeRecursive(&fn_bc, op.add_brand);
}

test "F7: private setter in class" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { set #x(value) { this._x = value; } }");
    defer fn_bc.deinit(env.rt);

    try expectOpcode(fn_bc.code, op.define_class);
    try expectOpcodeRecursive(&fn_bc, op.set_home_object);
    try expectOpcodeRecursive(&fn_bc, op.add_brand);
}

test "F7: paired private accessor shares one instance brand prologue" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { get #x() { return this._x; } set #x(value) { this._x = value; } }");
    defer fn_bc.deinit(env.rt);

    try expectOpcode(fn_bc.code, op.define_class);
    try expectOpcodeRecursive(&fn_bc, op.set_home_object);
    // "shares ONE prologue" is the claim under test, and a presence check
    // passes even if each accessor brands separately. This class has exactly
    // two legitimate `add_brand` sites: the prototype brand that
    // `emitClassPrivateBrands` writes into the top-level class code, and the
    // dormant instance-brand prologue in the fields-init child function. A
    // per-accessor brand would make it three.
    try std.testing.expectEqual(@as(usize, 1), countOpcode(fn_bc.code, op.add_brand));
    try std.testing.expectEqual(@as(usize, 2), countOpcodeRecursive(&fn_bc, op.add_brand));
}

test "F7: private name in uses scope temp before resolver" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "class C { #x; m(o) { return #x in o; } }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    var saw_temp = false;
    for (state.function_def.child_list) |child| {
        if (std.mem.indexOfScalar(u8, fdPhase1Code(child), op.scope_in_private_field) != null) {
            saw_temp = true;
            break;
        }
    }
    try std.testing.expect(saw_temp);

    try state.emitReturnUndefined();
    var lowered = try Lowered.finalize(&env, &state, .body);
    defer lowered.deinit(env.rt);
    try expectOpcodeRecursive(&lowered, op.private_in);
}

test "unresolved descendant lookup threads direct eval var objects inside-out" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms,
        \\function outer() {
        \\  eval("");
        \\  function middle() {
        \\    eval("");
        \\    return function inner() { return missing; };
        \\  }
        \\}
    );
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseProgramStatements(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    // QuickJS does not blanket-copy every ancestor <var> object during
    // add_eval_variables. The ordinary inner function acquires them only when
    // resolve_scope_var proves that `missing` crosses those dynamic
    // environments. Run the real finalization pass before asserting that
    // resolution-time chain.
    try state.emitReturnUndefined();
    var lowered = try Lowered.finalize(&env, &state, .body);
    defer lowered.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 1), state.function_def.child_list.len);
    const outer_fd = state.function_def.child_list[0];
    try std.testing.expect(outer_fd.var_object_idx != null);
    try std.testing.expectEqual(@as(usize, 1), outer_fd.child_list.len);
    const middle_fd = outer_fd.child_list[0];
    try std.testing.expect(middle_fd.var_object_idx != null);
    try std.testing.expectEqual(@as(usize, 1), middle_fd.child_list.len);

    // W1c3 moves closure-name owners out of finalized FunctionDefs. Inspect
    // the published artifacts while retaining compile-only source indices from
    // the raw FunctionDef shells for the topology comparison below.
    const outer = findFunctionConstantNamed(&lowered, env.rt, "outer") orelse return error.TestExpectedEqual;
    const middle = findFunctionConstantNamed(outer, env.rt, "middle") orelse return error.TestExpectedEqual;
    const inner = findFunctionConstantNamed(middle, env.rt, "inner") orelse return error.TestExpectedEqual;

    var middle_var_capture_idx: ?u16 = null;
    for (middle.closureVar(), 0..) |cv, idx| {
        if (cv.var_name == atom.ids.var_object and cv.closureType() == .local and cv.var_idx == outer_fd.var_object_idx.?) {
            middle_var_capture_idx = @intCast(idx);
            break;
        }
    }
    const outer_ref_idx = middle_var_capture_idx orelse return error.TestExpectedEqual;

    var object_capture_count: usize = 0;
    for (inner.closureVar()) |cv| {
        if (cv.var_name == atom.ids.var_object) object_capture_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), object_capture_count);
    try std.testing.expectEqual(atom.ids.var_object, inner.closureVar()[0].var_name);
    try std.testing.expectEqual(function_def_mod.ClosureType.local, inner.closureVar()[0].closureType());
    try std.testing.expectEqual(middle_fd.var_object_idx.?, inner.closureVar()[0].var_idx);
    try std.testing.expectEqual(atom.ids.var_object, inner.closureVar()[1].var_name);
    try std.testing.expectEqual(function_def_mod.ClosureType.ref, inner.closureVar()[1].closureType());
    try std.testing.expectEqual(outer_ref_idx, inner.closureVar()[1].var_idx);
}

test "direct eval pseudo var objects follow eval and parameter-expression gates" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const name = try env.rt.internAtom("test");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms,
        \\function defaults(a = eval("")) { eval(""); }
        \\function pattern({ a = eval("") }) { eval(""); }
        \\function rest(...values) { eval(""); }
    );
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseProgramStatements(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    try state.emitReturnUndefined();
    var lowered = try Lowered.finalize(&env, &state, .body);
    defer lowered.deinit(env.rt);

    try std.testing.expectEqual(@as(usize, 3), state.function_def.child_list.len);
    const defaults = state.function_def.child_list[0];
    try std.testing.expect(defaults.has_parameter_expressions);
    try std.testing.expect(defaults.var_object_idx != null);
    try std.testing.expect(defaults.arg_var_object_idx != null);

    const pattern = state.function_def.child_list[1];
    try std.testing.expect(pattern.has_parameter_expressions);
    try std.testing.expect(pattern.var_object_idx != null);
    try std.testing.expect(pattern.arg_var_object_idx != null);

    const rest = state.function_def.child_list[2];
    try std.testing.expect(!rest.has_parameter_expressions);
    try std.testing.expect(rest.var_object_idx != null);
    try std.testing.expectEqual(@as(?u16, null), rest.arg_var_object_idx);

    const eval_name = try env.rt.internAtom("eval-test");
    var eval_lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "eval('')");
    var eval_state = try ParseState.initFromRuntime(&eval_lex, env.rt, env.rt.atoms, eval_name);
    defer eval_state.deinit(env.rt);
    try eval_state.enableEvalReturn();
    try parser_core.parseProgramStatements(&eval_state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    try eval_state.finalizeEvalReturn();
    var eval_lowered = try Lowered.finalize(&env, &eval_state, .body);
    defer eval_lowered.deinit(env.rt);

    try std.testing.expect(eval_state.function_def.is_eval);
    try std.testing.expect(eval_state.function_def.has_eval_call);
    try std.testing.expectEqual(@as(?u16, null), eval_state.function_def.var_object_idx);
    try std.testing.expectEqual(@as(?u16, null), eval_state.function_def.arg_var_object_idx);
}

test "parameter pre-scan balances regexp and template delimiters like QuickJS" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const name = try env.rt.internAtom("parameter-balanced-scan");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms,
        \\function regular(a = /[)=}]/, { b = `x${/[}]/.test("}")}` } = {}) {}
        \\const arrow = (a = /[)]/, b = { x: /[=]/ }) => [a, b];
    );
    var state = try ParseState.initWithRuntime(env.rt, &lex, name);
    defer state.deinit(env.rt);

    try parser_core.parseProgramStatements(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    try std.testing.expectEqual(@as(usize, 2), state.function_def.child_list.len);
    try std.testing.expect(state.function_def.child_list[0].has_parameter_expressions);
    try std.testing.expect(state.function_def.child_list[1].has_parameter_expressions);
}

test "parameter initializer direct eval emits active global-declaration carriers" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const x_atom = try rt.internAtom("parameterEvalHoist");
    const cases = [_]struct {
        source: []const u8,
        function_declaration: bool,
    }{
        .{ .source = "var parameterEvalHoist = 1;", .function_declaration = false },
        .{ .source = "function parameterEvalHoist() {}", .function_declaration = true },
    };

    for (cases) |case| {
        var parsed = try compileForTest(rt, case.source, .{
            .mode = .eval_direct,
            .filename = "<eval>",
            .eval_in_parameter_initializer = true,
        });
        defer parsed.deinit();

        const metadata = globalDeclarationClosureNamed(&parsed, rt, "parameterEvalHoist") orelse
            return error.TestExpectedEqual;
        try std.testing.expectEqual(x_atom, metadata.var_name);
        try std.testing.expect(!metadata.isLexical());
        try std.testing.expect(parsed.isGlobalVar());
        if (case.function_declaration) {
            try std.testing.expectEqual(function_def.VarKind.global_function_decl, metadata.varKind());
            try std.testing.expectEqual(@as(usize, 1), countFunctionClosures(parsed.byteCode()));
        } else {
            try std.testing.expectEqual(function_def.VarKind.normal, metadata.varKind());
            // `force_init` is compile-only. QuickJS clears the effective force
            // bit when the first matching GLOBAL_DECL carrier is found, so no
            // redundant prologue store survives; only the source initializer's
            // ordinary dynamic-global store remains.
            try std.testing.expectEqual(@as(usize, 0), countPutVarRefStores(parsed.byteCode()));
            try std.testing.expect(countOpcode(parsed.byteCode(), op.put_var) >= 1);
        }
    }
}

test "nested direct eval does not capture a parent global declaration carrier" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "let parentGlobal = 1; function readsByEval() { return eval('parentGlobal'); }",
        .{ .mode = .script, .filename = "direct-eval-global-carrier.js" },
    );
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    const child = findFunctionConstantNamed(&parsed, rt, "readsByEval") orelse
        return error.TestExpectedEqual;
    for (child.closureVar()) |cv| {
        const name = rt.atoms.name(cv.var_name) orelse continue;
        // qjs add_closure_variables skips GLOBAL, GLOBAL_REF, and GLOBAL_DECL:
        // eval resolves this name through its global environment instead of
        // turning the parent's declaration carrier into an ordinary REF.
        try std.testing.expect(!std.mem.eql(u8, name, "parentGlobal"));
    }
}

test "F7: class with extends (derived constructor)" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatement(&env, "class C extends B { constructor(x) { super(x); } }");
    defer fn_bc.deinit(env.rt);

    try expectOpcode(fn_bc.code, op.define_class);
    try std.testing.expect(countOpcode(fn_bc.code, op.get_var) > 0);
}

test "F7: class without extends (base constructor)" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "class C { constructor(x) { this.x = x; } }");
    defer fn_bc.deinit(env.rt);

    try expectOpcode(fn_bc.code, op.define_class);
    try std.testing.expect(countOpcodeRecursive(&fn_bc, op.put_field) > 0);
}

test "F8: basic import statement" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "import x from 'module'");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 1, 1, 0, 0, 0);
    try expectModuleRequest(&env, record, 0, "module");
    try expectModuleImport(&env, record, 0, 0, "default", "x");
}

test "F8: side-effect import" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "import 'module'");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 1, 0, 0, 0, 0);
    try expectModuleRequest(&env, record, 0, "module");
}

test "F8: named imports" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "import { x, y } from 'module'");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 1, 2, 0, 0, 0);
    try expectModuleRequest(&env, record, 0, "module");
    try expectModuleImport(&env, record, 0, 0, "x", "x");
    try expectModuleImport(&env, record, 1, 0, "y", "y");
}

test "F8: renamed imports" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "import { x as a, y as b } from 'module'");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 1, 2, 0, 0, 0);
    try expectModuleRequest(&env, record, 0, "module");
    try expectModuleImport(&env, record, 0, 0, "x", "a");
    try expectModuleImport(&env, record, 1, 0, "y", "b");
}

test "F8: namespace import" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "import * as ns from 'module'");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 1, 1, 0, 0, 0);
    try expectModuleRequest(&env, record, 0, "module");
    try expectModuleImport(&env, record, 0, 0, "*", "ns");
}

test "F8: mixed import" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "import x, { y } from 'module'");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 1, 2, 0, 0, 0);
    try expectModuleRequest(&env, record, 0, "module");
    try expectModuleImport(&env, record, 0, 0, "default", "x");
    try expectModuleImport(&env, record, 1, 0, "y", "y");
}

test "F8: export named" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleRefStatement(&env, "let x, y; export { x, y }");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 0, 0, 2, 0, 0);
    try expectModuleExport(&env, record, 0, "x", "x");
    try expectModuleExport(&env, record, 1, "y", "y");
}

test "F8: export renamed" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleRefStatement(&env, "let x, y; export { x as a, y as b }");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 0, 0, 2, 0, 0);
    try expectModuleExport(&env, record, 0, "a", "x");
    try expectModuleExport(&env, record, 1, "b", "y");
}

test "F8: export default expression" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "export default 42");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 0, 0, 1, 0, 0);
    try expectModuleExport(&env, record, 0, "default", "*default*");
    const carrier = declarationClosureNamed(&fn_bc, env.rt, "*default*") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(function_def.ClosureType.module_decl, carrier.closureType());
    try std.testing.expect(carrier.isLexical());
}

test "F8: export default function" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "export default function f() {}");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 0, 0, 1, 0, 0);
    try expectModuleExport(&env, record, 0, "default", "f");
}

test "anonymous default function uses a star-default global function carrier" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var parsed = try compileForTest(
        env.rt,
        "export default function() {}",
        .{ .mode = .module, .filename = "anonymous-default-function.mjs" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
    const fn_bc = parsed.functionBytecode() orelse return error.TestExpectedEqual;

    const record = parsed.moduleRecord() orelse return error.TestExpectedEqual;
    try expectModuleRecordCounts(record, 0, 0, 1, 0, 0);
    try expectModuleExport(&env, record, 0, "default", "*default*");
    var found_function_constant = false;
    for (fn_bc.cpoolSlice()) |value| {
        if (functionBytecodeFromValue(value) != null) {
            found_function_constant = true;
            break;
        }
    }
    try std.testing.expect(found_function_constant);

    const carrier = carrier: {
        const closure_vars = fn_bc.closureVar();
        for (closure_vars, 0..) |cv, idx| {
            if (std.mem.eql(u8, env.rt.atoms.name(cv.var_name) orelse "", "*default*")) {
                break :carrier &closure_vars[idx];
            }
        }
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqual(function_def.ClosureType.module_decl, carrier.closureType());
    try std.testing.expectEqual(function_def.VarKind.global_function_decl, carrier.varKind());
    try std.testing.expect(!carrier.isLexical());
}

test "F8: export default class" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "export default class C {}");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 0, 0, 1, 0, 0);
    try expectModuleExport(&env, record, 0, "default", "C");
    const carrier = declarationClosureNamed(&fn_bc, env.rt, "C") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(function_def.ClosureType.module_decl, carrier.closureType());
    try std.testing.expect(carrier.isLexical());
}

test "anonymous default class uses the lexical star-default carrier" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "export default class {}");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 0, 0, 1, 0, 0);
    try expectModuleExport(&env, record, 0, "default", "*default*");
    const carrier = declarationClosureNamed(&fn_bc, env.rt, "*default*") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(function_def.ClosureType.module_decl, carrier.closureType());
    try std.testing.expect(carrier.isLexical());
}

test "F8: export star" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "export * from 'module'");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 1, 0, 0, 0, 1);
    try expectModuleRequest(&env, record, 0, "module");
    try expectModuleStarExport(record, 0, 0);
}

test "F8: export star as namespace" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "export * as ns from 'module'");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 1, 0, 0, 1, 0);
    try expectModuleRequest(&env, record, 0, "module");
    try expectModuleIndirectExport(&env, record, 0, 0, "ns", "*");
    try std.testing.expect(record.indirect_exports[0].is_namespace);
}

test "F8: export from" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "export { x, y } from 'module'");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 1, 0, 0, 2, 0);
    try expectModuleRequest(&env, record, 0, "module");
    try expectModuleIndirectExport(&env, record, 0, 0, "x", "x");
    try expectModuleIndirectExport(&env, record, 1, 0, "y", "y");
}

test "F8: export const" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "export const x = 1");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 0, 0, 1, 0, 0);
    try expectModuleExport(&env, record, 0, "x", "x");
}

test "F8: export function" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "export function f() {}");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 0, 0, 1, 0, 0);
    try expectModuleExport(&env, record, 0, "f", "f");
}

test "F8: export class" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseModuleStatement(&env, "export class C {}");
    defer fn_bc.deinit(env.rt);

    const record = try moduleRecord(&fn_bc);
    try expectModuleRecordCounts(record, 0, 0, 1, 0, 0);
    try expectModuleExport(&env, record, 0, "C", "C");
}

// ---- F9 Generator / Async / Await tests ----

test "F9: async function expression" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExprWithTopLevelChildren(&env, "async function() {}");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.async, child.functionKind());
    try std.testing.expect(!child.hasPrototype());
    try expectOpcode(child.byteCode(), op.return_async);
}

test "F9: async arrow function" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExprWithTopLevelChildren(&env, "async () => {}");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.async, child.functionKind());
    try std.testing.expect(!child.hasPrototype());
    try expectOpcode(child.byteCode(), op.return_async);
}

test "F9: async function declaration" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "async function f() {}");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try expectAtomName(&env, child.func_name, "f");
    try std.testing.expectEqual(function_def_mod.FunctionKind.async, child.functionKind());
    try expectOpcode(child.byteCode(), op.return_async);
}

test "F9: async function declaration with parameters" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "async function f(x, y) {}");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.async, child.functionKind());
    try std.testing.expectEqual(@as(usize, 2), child.argVarDefs().len);
    try expectAtomName(&env, child.argVarDefs()[0].var_name, "x");
    try expectAtomName(&env, child.argVarDefs()[1].var_name, "y");
}

test "F9: async function declaration with body" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "async function f() { return 42; }");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.async, child.functionKind());
    try expectOpcode(child.byteCode(), op.push_i8);
    try expectOpcode(child.byteCode(), op.return_async);
}

test "F9: yield outside generator error" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const result = parseStatement(&env, "yield 42");
    try std.testing.expectError(error.YieldOutsideGenerator, result);
}

test "F9: await outside async function error" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const result = parseStatement(&env, "await x");
    try std.testing.expectError(error.AwaitOutsideAsyncFunction, result);
}

test "F9: await inside async function no error" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseStatementWithTopLevelChildren(&env, "async function f() { await x; }");
    defer fn_bc.deinit(env.rt);

    const child = try expectFunctionConstant(&fn_bc, 0);
    try std.testing.expectEqual(function_def_mod.FunctionKind.async, child.functionKind());
    try expectOpcode(child.byteCode(), op.await);
    try expectOpcode(child.byteCode(), op.return_async);
}

// ---- Object literal enhancements ----

test "Object literal: computed property name" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ [x]: 1 }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.object, fn_bc.code[0]);
    try std.testing.expect(countSubOpcode(fn_bc.code, engine.bytecode.opcode.ext0_sub.to_propkey) > 0);
    try expectOpcode(fn_bc.code, op.define_array_el);
}

test "Object literal: method shorthand" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ method() {} }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.object_slots4, fn_bc.code[0]);
    try expectOpcode(fn_bc.code, op.define_method);
}

test "Object literal: spread" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var fn_bc = try parseExpr(&env, "{ ...obj }");
    defer fn_bc.deinit(env.rt);

    try std.testing.expectEqual(op.object, fn_bc.code[0]);
    try expectOpcode(fn_bc.code, op.copy_data_properties);
}

test "Object literal: get/set shorthand is accepted" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const accepted = [_][]const u8{
        "{get}",
        "{get,}",
        "{a:1,get}",
        "{set}",
        "{set,}",
        "{a:1,set}",
    };
    for (accepted) |src| {
        var fn_bc = try parseExpr(&env, src);
        defer fn_bc.deinit(env.rt);
        try std.testing.expectEqual(op.object_slots4, fn_bc.code[0]);
        try expectOpcode(fn_bc.code, op.define_field);
    }
}

test "async arrow accepts sloppy context-keyword binding identifiers" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const accepted = [_][]const u8{
        "var f = async yield => 1;",
        "var f = async let => 1;",
        "var f = async static => 1;",
        "var f = async implements => 1;",
        "var f = async interface => 1;",
        "var f = async package => 1;",
        "var f = async private => 1;",
        "var f = async protected => 1;",
        "var f = async public => 1;",
        "var f = async x => 1;",
        "var f = async of => 1;",
        "var f = async async => 1;",
        "var f = yield => 1;",
        "var f = static => 1;",
        "var f = let => 1;",
        "var f = async (yield) => 1;",
    };
    for (accepted) |src| {
        var fn_bc = try parseStatement(&env, src);
        defer fn_bc.deinit(env.rt);
    }

    // +Await makes `await` illegal as AsyncArrowBindingIdentifier.
    try expectParseStatementError(&env, "var f = async await => 1;");
}

test "for-in/of var binding rejects yield in generators and await in async" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    try expectParseStatementError(&env, "function* g(){ for (var yield of [1]) ; }");
    try expectParseStatementError(&env, "function* g(){ for (var yield in {a:1}) ; }");
    try expectParseStatementError(&env, "async function f(){ for (var await of [1]) ; }");
    try expectParseStatementError(&env, "async function* f(){ for (var await of [1]) ; }");
    try expectParseStatementError(&env, "function* g(){ for (var yield = 1 in {a:1}) ; }");
    try expectParseStatementError(&env, "function* g(){ var yield; }");
    try expectParseStatementError(&env, "async function f(){ var await; }");

    var sloppy_of = try parseStatement(&env, "for (var yield of [1]) ;");
    defer sloppy_of.deinit(env.rt);
    var sloppy_in = try parseStatement(&env, "for (var yield in {a:1}) ;");
    defer sloppy_in.deinit(env.rt);
}

test "switch case after while-family still emits a fallthrough skip-goto" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const accepted = [_][]const u8{
        "switch(0){ case 0: while(true){break;} case 1: ; }",
        "switch(0){ case 0: while(1)break; case 1: ; }",
        "switch(0){ case 0: lbl:while(true){break lbl;} case 1: ; }",
        "switch(0){ case 0: for(;;){break;} case 1: ; }",
        "switch(0){ case 0: do{break;}while(0); case 1: ; }",
        "switch(0){ case 0: if(false) break; y(); case 1: z(); }",
    };
    for (accepted) |src| {
        var fn_bc = try parseStatement(&env, src);
        defer fn_bc.deinit(env.rt);
    }
}

// =====================================================================
// F10.1a — FunctionDef integration tests
// =====================================================================
//
// Validates that the parser's `function_def` companion structure is
// populated correctly from `var` / `let` / `const` declarations and
// nested lexical scopes. These tests do NOT exercise bytecode emission
// — they introspect `state.function_def` directly so the FunctionDef
// data path can be validated independently of the pipeline.
//
// These tests cover the FunctionDef-side data that the finalize pipeline
// consumes, without depending on full bytecode emission.

const Phase1ScopeEventKind = enum { enter, leave };

const Phase1ScopeEvent = struct {
    kind: Phase1ScopeEventKind,
    scope: u16,
    pc: usize,
};

const ExpectedPhase1ScopeEvent = struct {
    kind: Phase1ScopeEventKind,
    scope: u16,
};

fn tracePhase1ScopeEvents(code: []const u8, storage: []Phase1ScopeEvent) ![]const Phase1ScopeEvent {
    var count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode_id = code[pc];
        const size: usize = @intCast(engine.bytecode.opcode.sizeOfPhase1(opcode_id));
        if (size == 0 or pc + size > code.len) return error.TestUnexpectedResult;
        if (opcode_id == op.enter_scope or opcode_id == op.leave_scope) {
            if (count == storage.len or size < 3) return error.TestUnexpectedResult;
            storage[count] = .{
                .kind = if (opcode_id == op.enter_scope) .enter else .leave,
                .scope = std.mem.readInt(u16, code[pc + 1 ..][0..2], .little),
                .pc = pc,
            };
            count += 1;
        }
        pc += size;
    }
    return storage[0..count];
}

fn expectPhase1ScopeEvents(code: []const u8, expected: []const ExpectedPhase1ScopeEvent) !void {
    var storage: [128]Phase1ScopeEvent = undefined;
    const actual = try tracePhase1ScopeEvents(code, &storage);
    try std.testing.expectEqual(expected.len, actual.len);
    for (actual, expected) |event, want| {
        try std.testing.expectEqual(want.kind, event.kind);
        try std.testing.expectEqual(want.scope, event.scope);
    }
}

fn findPhase1Opcode(code: []const u8, opcode_id: u8, start_pc: usize) !?usize {
    var pc = start_pc;
    while (pc < code.len) {
        const current = code[pc];
        const size: usize = @intCast(engine.bytecode.opcode.sizeOfPhase1(current));
        if (size == 0 or pc + size > code.len) return error.TestUnexpectedResult;
        if (current == opcode_id) return pc;
        pc += size;
    }
    return null;
}

fn countPhase1Opcode(code: []const u8, opcode_id: u8) !usize {
    var count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const current = code[pc];
        const size: usize = @intCast(engine.bytecode.opcode.sizeOfPhase1(current));
        if (size == 0 or pc + size > code.len) return error.TestUnexpectedResult;
        if (current == opcode_id) count += 1;
        pc += size;
    }
    return count;
}

/// The compact phase-1 stream a FunctionDef's Builder holds while the parse
/// is still live.
fn fdPhase1Code(fd: *const engine.bytecode.FunctionDef) []const u8 {
    const b = fd.builder orelse return &.{};
    return b.code[0..b.code_len];
}

/// Output offset a parser-created LabelId is bound at, in the compact stream.
/// The compact encoding stores the LabelId in the jump operand; the target is
/// the slot's bound offset, which is what the legacy absolute operand used to
/// carry directly.
fn fdLabelOffset(fd: *const engine.bytecode.FunctionDef, label_index: u32) u32 {
    return fd.builder.?.label_slots[label_index].bound_offset;
}

/// The parser's compact phase-1 stream, kept alive with the ParseState that
/// owns it so the byte-sequence tests below can inspect the pre-lowering
/// form: temp opcodes, the atom ledger, and the FunctionDef constant pool.
const Raw = struct {
    lex: *QjsLexer,
    state: *ParseState,
    code: []const u8,
    atom_operands: []const core.Atom,
    constants: Lowered.Constants,

    const Entry = enum { statement, expression_with_runtime };

    fn parse(env: *TestEnv, name: []const u8, src: []const u8, entry: Entry) !Raw {
        const name_atom = try env.rt.internAtom(name);
        const lex = try std.testing.allocator.create(QjsLexer);
        errdefer std.testing.allocator.destroy(lex);
        lex.* = QjsLexer.init(std.testing.allocator, env.rt.atoms, src);
        errdefer lex.deinit();
        const state = try std.testing.allocator.create(ParseState);
        errdefer std.testing.allocator.destroy(state);
        switch (entry) {
            .statement => {
                state.* = try ParseState.initFromRuntime(lex, env.rt, env.rt.atoms, name_atom);
                errdefer state.deinit(env.rt);
                test_entry.configureScriptRoot(state);
                try state.beginProgramEmission();
                try parser_core.parseStatementOrDecl(state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
            },
            .expression_with_runtime => {
                state.* = try ParseState.initWithRuntime(env.rt, lex, name_atom);
                errdefer state.deinit(env.rt);
                try parser_core.parseExpr(state);
            },
        }
        const b = state.function_def.builder.?;
        return .{
            .lex = lex,
            .state = state,
            .code = b.code[0..b.code_len],
            .atom_operands = b.atom_operands[0..b.atom_len],
            .constants = .{ .values = state.function_def.cpool },
        };
    }

    pub fn deinit(self: *Raw, rt: *core.JSRuntime) void {
        self.state.deinit(rt);
        std.testing.allocator.destroy(self.state);
        self.lex.deinit();
        std.testing.allocator.destroy(self.lex);
        self.* = undefined;
    }
};

fn parseRawStatement(env: *TestEnv, src: []const u8) !Raw {
    return Raw.parse(env, "scope-events", src, .statement);
}

test "finished class initializers and default constructor release builder growth capacity" {
    var env = try TestEnv.init();
    defer env.deinit();
    var raw = try parseRawStatement(&env, "class C { value = 1; static count = 2; static { this.count++; } }");
    defer raw.deinit(env.rt);
    const children = raw.state.function_def.child_list;
    try std.testing.expectEqual(@as(usize, 3), children.len);
    for (children) |child| {
        const b = child.builder.?;
        try std.testing.expectEqual(@as(usize, b.code_len), b.code.len);
        try std.testing.expectEqual(@as(usize, b.label_len), b.label_slots.len);
        try std.testing.expectEqual(@as(usize, b.source_len), b.source_slots.len);
    }
}

fn parseRawExprWithRuntime(env: *TestEnv, src: []const u8) !Raw {
    return Raw.parse(env, "runtime-expression", src, .expression_with_runtime);
}

fn parseRawTSProgram(env: *TestEnv, src: []const u8) !test_entry.Program {
    return test_entry.parseAndCompileV2TestProgram(
        env.rt,
        std.testing.allocator,
        "scope-events-ts",
        src,
        .{},
    );
}

test "escapedIdentifier reserved-word CurrentContext shares the Binding walk" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const rejected = [_][]const u8{
        "\\u0069f;",
        "var \\u0069f;",
        // `let` is reserved only in strict code (shorthand included).
        "'use strict'; 0, { l\\u0065t } = {};",
    };
    for (rejected) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "escaped-reserved.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
    }
}

test "emitterOpU16 and NoSource share the u16 opcode walk" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    {
        var function = try parseRawStatement(&env, "{}");
        defer function.deinit(env.rt);
        try std.testing.expect((try countPhase1Opcode(function.code, op.enter_scope)) > 0);
    }
    {
        var function = try parseRawExprWithRuntime(&env, "[]");
        defer function.deinit(env.rt);
        try std.testing.expect((try countPhase1Opcode(function.code, op.array_from)) > 0);
    }
}

test "emitterPushConst and Owned share the cpool patch walk" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    {
        var function = try parseRawExprWithRuntime(&env, "3.5");
        defer function.deinit(env.rt);
        try std.testing.expect((try countPhase1Opcode(function.code, op.push_const)) > 0);
    }
    {
        var function = try parseRawExprWithRuntime(&env, "/a+/gi");
        defer function.deinit(env.rt);
        try std.testing.expect((try countPhase1Opcode(function.code, op.push_const)) >= 2);
        try std.testing.expect((try countPhase1Opcode(function.code, op.regexp)) > 0);
    }
}

test "emitterOp NoSource and At share the plain opcode walk" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    {
        var function = try parseRawStatement(&env, "throw x;");
        defer function.deinit(env.rt);
        try std.testing.expect((try countPhase1Opcode(function.code, op.throw)) > 0);
    }
    {
        var function = try parseRawStatement(&env, "x += 1;");
        defer function.deinit(env.rt);
        try std.testing.expect((try countPhase1Opcode(function.code, op.add)) > 0);
    }
}

test "emitScope var wrappers keep phase-1 opcode pairs" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    const Case = struct { src: []const u8, opcode: u8 };
    const cases = [_]Case{
        .{ .src = "x;", .opcode = op.scope_get_var },
        .{ .src = "x = 1;", .opcode = op.scope_put_var },
        .{ .src = "let y;", .opcode = op.scope_put_var_init },
        .{ .src = "let y = 1;", .opcode = op.scope_put_var_init },
        .{ .src = "var z = 1;", .opcode = op.scope_put_var },
        .{ .src = "typeof w;", .opcode = op.scope_get_var_undef },
    };
    for (cases) |c| {
        var function = try parseRawStatement(&env, c.src);
        defer function.deinit(env.rt);
        try std.testing.expect((try countPhase1Opcode(function.code, c.opcode)) > 0);
    }

    var program = try parseRawTSProgram(&env, "enum E { A }");
    defer program.deinit(env.rt);
    const enum_code = program.phase1Code();
    try std.testing.expect((try countPhase1Opcode(enum_code, op.scope_get_var_undef)) > 0);
    try std.testing.expect((try countPhase1Opcode(enum_code, op.scope_put_var)) > 0);
}

test "M-SCOPE event producers: ordinary scopes match QuickJS phase-1 events" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    {
        var function = try parseRawStatement(&env, "{}");
        defer function.deinit(env.rt);
        try expectPhase1ScopeEvents(function.code, &.{
            .{ .kind = .enter, .scope = 1 },
        });
    }
    {
        var function = try parseRawStatement(&env, "{;}");
        defer function.deinit(env.rt);
        try expectPhase1ScopeEvents(function.code, &.{
            .{ .kind = .enter, .scope = 1 },
            .{ .kind = .enter, .scope = 2 },
            .{ .kind = .leave, .scope = 2 },
        });
    }
    {
        var function = try parseRawStatement(&env, "if (true) ;");
        defer function.deinit(env.rt);
        try expectPhase1ScopeEvents(function.code, &.{
            .{ .kind = .enter, .scope = 1 },
        });
    }
    {
        var function = try parseRawStatement(&env, "for (;;) ;");
        defer function.deinit(env.rt);
        try expectPhase1ScopeEvents(function.code, &.{
            .{ .kind = .enter, .scope = 1 },
            .{ .kind = .enter, .scope = 2 },
            .{ .kind = .leave, .scope = 2 },
            .{ .kind = .leave, .scope = 2 },
        });
    }
    {
        var function = try parseRawStatement(&env, "for (let i = 0;;) ;");
        defer function.deinit(env.rt);
        try expectPhase1ScopeEvents(function.code, &.{
            .{ .kind = .enter, .scope = 1 },
            .{ .kind = .enter, .scope = 2 },
            .{ .kind = .leave, .scope = 2 },
            .{ .kind = .leave, .scope = 2 },
            .{ .kind = .leave, .scope = 2 },
        });
    }
    inline for (.{
        "for (let value of []) ;",
        "for (let key in {}) ;",
    }) |source| {
        var function = try parseRawStatement(&env, source);
        defer function.deinit(env.rt);
        try expectPhase1ScopeEvents(function.code, &.{
            .{ .kind = .enter, .scope = 1 },
            .{ .kind = .enter, .scope = 2 },
            .{ .kind = .leave, .scope = 2 },
            .{ .kind = .leave, .scope = 2 },
            .{ .kind = .leave, .scope = 2 },
        });
    }
}

test "M-SCOPE event producers: switch with and class layers are eventful" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    inline for (.{
        "switch (0) { default: ; }",
        "with ({}) ;",
    }) |source| {
        var function = try parseRawStatement(&env, source);
        defer function.deinit(env.rt);
        try expectPhase1ScopeEvents(function.code, &.{
            .{ .kind = .enter, .scope = 1 },
            .{ .kind = .enter, .scope = 2 },
            .{ .kind = .leave, .scope = 2 },
        });
    }

    var class_function = try parseRawStatement(&env, "class C {}");
    defer class_function.deinit(env.rt);
    try expectPhase1ScopeEvents(class_function.code, &.{
        .{ .kind = .enter, .scope = 1 },
        .{ .kind = .enter, .scope = 2 },
        .{ .kind = .enter, .scope = 3 },
        .{ .kind = .leave, .scope = 3 },
        .{ .kind = .leave, .scope = 2 },
    });

    var heritage_function = try parseRawStatement(
        &env,
        "var cls = class C extends (probe = function () { return C; }, Object) {};",
    );
    defer heritage_function.deinit(env.rt);
    var event_storage: [8]Phase1ScopeEvent = undefined;
    const heritage_events = try tracePhase1ScopeEvents(heritage_function.code, &event_storage);
    try std.testing.expectEqual(@as(usize, 5), heritage_events.len);

    const define_class_pc = (try findPhase1Opcode(heritage_function.code, op.define_class, 0)) orelse
        return error.TestUnexpectedResult;
    var last_class_init_pc: ?usize = null;
    var pc = define_class_pc;
    while (pc < heritage_function.code.len) {
        const opcode_id = heritage_function.code[pc];
        const size: usize = @intCast(engine.bytecode.opcode.sizeOfPhase1(opcode_id));
        if (size == 0 or pc + size > heritage_function.code.len) return error.TestUnexpectedResult;
        if (opcode_id == op.put_loc_check_init) last_class_init_pc = pc;
        pc += size;
    }
    const init_pc = last_class_init_pc orelse return error.TestUnexpectedResult;
    // QuickJS closes the private and class-name scopes only after both
    // deferred class locals have been initialized. Closing the class-name
    // scope earlier detaches a heritage closure from the still-TDZ slot.
    try std.testing.expect(heritage_events[3].pc > init_pc);
    try std.testing.expect(heritage_events[4].pc > heritage_events[3].pc);
}

test "M-SCOPE event producers: catch binding wrapper and body leave in LIFO order" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    {
        var function = try parseRawStatement(&env, "try {} catch (caught) {;}");
        defer function.deinit(env.rt);
        try expectPhase1ScopeEvents(function.code, &.{
            .{ .kind = .enter, .scope = 1 },
            .{ .kind = .enter, .scope = 2 },
            .{ .kind = .enter, .scope = 3 },
            .{ .kind = .enter, .scope = 4 },
            .{ .kind = .leave, .scope = 4 },
            .{ .kind = .leave, .scope = 3 },
            .{ .kind = .leave, .scope = 2 },
        });
    }
    {
        var function = try parseRawStatement(&env, "try {} catch (caught) {}");
        defer function.deinit(env.rt);
        try expectPhase1ScopeEvents(function.code, &.{
            .{ .kind = .enter, .scope = 1 },
            .{ .kind = .enter, .scope = 2 },
            .{ .kind = .enter, .scope = 3 },
            .{ .kind = .leave, .scope = 3 },
            .{ .kind = .leave, .scope = 2 },
        });
    }
    {
        var function = try parseRawStatement(&env, "try {} catch (caught) {;} finally {;}");
        defer function.deinit(env.rt);
        try expectPhase1ScopeEvents(function.code, &.{
            .{ .kind = .enter, .scope = 1 },
            .{ .kind = .enter, .scope = 2 },
            .{ .kind = .enter, .scope = 3 },
            .{ .kind = .enter, .scope = 4 },
            .{ .kind = .leave, .scope = 4 },
            .{ .kind = .leave, .scope = 3 },
            .{ .kind = .leave, .scope = 2 },
            .{ .kind = .enter, .scope = 5 },
            .{ .kind = .leave, .scope = 5 },
        });
    }
}

test "M-SCOPE event producers: structural body scopes stay identity-only, namespace bodies are blocks" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    {
        var root = try parseRawStatement(&env, ";");
        defer root.deinit(env.rt);
        try expectPhase1ScopeEvents(root.code, &.{
            .{ .kind = .enter, .scope = 1 },
        });
    }
    {
        // A namespace body is a block scope of its own (tsc lowers it to an
        // IIFE), so it produces an ordinary enter/leave pair.
        var program = try parseRawTSProgram(&env, "namespace N { let value = 1; }");
        defer program.deinit(env.rt);
        try expectPhase1ScopeEvents(program.phase1Code(), &.{
            .{ .kind = .enter, .scope = 1 },
            .{ .kind = .enter, .scope = 2 },
            .{ .kind = .leave, .scope = 2 },
        });
    }

    const name = try env.rt.internAtom("scope-body-identities");
    var lex = QjsLexer.init(
        std.testing.allocator,
        env.rt.atoms,
        "function body(){;} function params(value = []){} const concise = () => 1; class C { field = 1; }",
    );
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureScriptRoot(&state);
    try parser_core.parseProgramStatements(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    var saw_body = false;
    var saw_params = false;
    var saw_concise = false;
    var saw_default_constructor = false;
    for (state.function_def.child_list) |child| {
        const child_name = env.rt.atoms.name(child.func_name) orelse "";
        if (std.mem.eql(u8, child_name, "body")) {
            saw_body = true;
            try expectPhase1ScopeEvents(fdPhase1Code(child), &.{
                .{ .kind = .enter, .scope = 1 },
            });
        } else if (std.mem.eql(u8, child_name, "params")) {
            saw_params = true;
            try expectPhase1ScopeEvents(fdPhase1Code(child), &.{
                .{ .kind = .enter, .scope = 1 },
                .{ .kind = .leave, .scope = 1 },
                .{ .kind = .enter, .scope = 2 },
            });
        } else if (child.func_type == .arrow) {
            saw_concise = true;
            try expectPhase1ScopeEvents(fdPhase1Code(child), &.{
                .{ .kind = .enter, .scope = 1 },
            });
        } else if (child.func_type == .class_constructor or child.func_type == .derived_class_constructor) {
            saw_default_constructor = true;
            try expectPhase1ScopeEvents(fdPhase1Code(child), &.{
                .{ .kind = .enter, .scope = 1 },
            });
        }
    }
    try std.testing.expect(saw_body);
    try std.testing.expect(saw_params);
    try std.testing.expect(saw_concise);
    try std.testing.expect(saw_default_constructor);
}

test "M-SCOPE abrupt control: labelled break and continue close nested scopes at the source" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    inline for (.{
        "outer: while (true) { { break outer; } }",
        "outer: while (true) { { continue outer; } }",
    }) |source| {
        var function = try parseRawStatement(&env, source);
        defer function.deinit(env.rt);
        try expectPhase1ScopeEvents(function.code, &.{
            .{ .kind = .enter, .scope = 1 },
            .{ .kind = .enter, .scope = 2 },
            .{ .kind = .enter, .scope = 3 },
            .{ .kind = .leave, .scope = 3 },
            .{ .kind = .leave, .scope = 2 },
            .{ .kind = .leave, .scope = 3 },
            .{ .kind = .leave, .scope = 2 },
        });

        const jump_pc = (try findPhase1Opcode(function.code, op.goto, 0)) orelse return error.TestExpectedEqual;
        var storage: [16]Phase1ScopeEvent = undefined;
        const events = try tracePhase1ScopeEvents(function.code, &storage);
        var before_jump: usize = 0;
        try std.testing.expectEqual(Phase1ScopeEventKind.enter, events[0].kind);
        try std.testing.expectEqual(@as(u16, 1), events[0].scope);
        for (events) |event| {
            if (event.pc < jump_pc) before_jump += 1;
        }
        try std.testing.expectEqual(@as(usize, 5), before_jump);
        try std.testing.expectEqual(Phase1ScopeEventKind.leave, events[before_jump - 2].kind);
        try std.testing.expectEqual(@as(u16, 3), events[before_jump - 2].scope);
        try std.testing.expectEqual(Phase1ScopeEventKind.leave, events[before_jump - 1].kind);
        try std.testing.expectEqual(@as(u16, 2), events[before_jump - 1].scope);
    }
}

test "M-SCOPE abrupt control: classic and for-of continue targets follow the body leave" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    try expectContinueTargetFollowsBodyLeave(
        &env,
        "outer: for (;;) { { continue outer; } }",
        10,
        5,
        7,
        3,
    );
    try expectContinueTargetFollowsBodyLeave(
        &env,
        "outer: for (const value of []) { { continue outer; } }",
        12,
        7,
        10,
        2,
    );
}

/// The labelled-continue jump must target the position immediately after the
/// body scope's leave event, which the compact stream expresses as the bound
/// offset of the LabelId the jump relocates to.
fn expectContinueTargetFollowsBodyLeave(
    env: *TestEnv,
    source: []const u8,
    expected_events: usize,
    jump_event: usize,
    target_event: usize,
    target_scope: u16,
) !void {
    const name = try env.rt.internAtom("scope-events");
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, source);
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureScriptRoot(&state);
    try state.beginProgramEmission();
    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    const code = fdPhase1Code(&state.function_def);
    var storage: [32]Phase1ScopeEvent = undefined;
    const events = try tracePhase1ScopeEvents(code, &storage);
    try std.testing.expectEqual(expected_events, events.len);
    const source_jump_pc = events[jump_event].pc + 3;
    try std.testing.expectEqual(op.goto, code[source_jump_pc]);
    const label_index = std.mem.readInt(u32, code[source_jump_pc + 1 ..][0..4], .little);
    try std.testing.expectEqual(
        @as(u32, @intCast(events[target_event].pc + 3)),
        fdLabelOffset(&state.function_def, label_index),
    );
    try std.testing.expectEqual(Phase1ScopeEventKind.leave, events[target_event].kind);
    try std.testing.expectEqual(target_scope, events[target_event].scope);
}

test "M-SCOPE abrupt control: crossed finally sees scope leaves before gosub" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    inline for (.{
        "outer: while (true) { try { { break outer; } } finally { ; } }",
        "outer: while (true) { try { { continue outer; } } finally { ; } }",
    }) |source| {
        var function = try parseRawStatement(&env, source);
        defer function.deinit(env.rt);
        const gosub_pc = (try findPhase1Opcode(function.code, op.gosub, 0)) orelse return error.TestExpectedEqual;
        var storage: [32]Phase1ScopeEvent = undefined;
        const events = try tracePhase1ScopeEvents(function.code, &storage);
        var before_gosub: usize = 0;
        for (events) |event| {
            if (event.pc < gosub_pc) before_gosub += 1;
        }
        try std.testing.expectEqual(@as(usize, 6), before_gosub);
        try std.testing.expectEqual(Phase1ScopeEventKind.leave, events[before_gosub - 2].kind);
        try std.testing.expectEqual(@as(u16, 4), events[before_gosub - 2].scope);
        try std.testing.expectEqual(Phase1ScopeEventKind.leave, events[before_gosub - 1].kind);
        try std.testing.expectEqual(@as(u16, 3), events[before_gosub - 1].scope);
    }
}

test "M-SCOPE negative contract: return cleanup and throw synthesize no scope leave" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    {
        const name = try env.rt.internAtom("return-scope-events");
        var lex = QjsLexer.init(
            std.testing.allocator,
            env.rt.atoms,
            "function f(){ for (const value of []) { try { return value; } finally { ; } } }",
        );
        var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
        defer state.deinit(env.rt);
        test_entry.configureScriptRoot(&state);
        try parser_core.parseProgramStatements(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
        try std.testing.expectEqual(@as(usize, 1), state.function_def.child_list.len);
        const child = state.function_def.child_list[0];

        const gosub_pc = (try findPhase1Opcode(fdPhase1Code(child), op.gosub, 0)) orelse return error.TestExpectedEqual;
        const iterator_close_pc = (try findPhase1Opcode(fdPhase1Code(child), op.iterator_close, gosub_pc)) orelse return error.TestExpectedEqual;
        const return_pc = (try findPhase1Opcode(fdPhase1Code(child), op.@"return", iterator_close_pc)) orelse return error.TestExpectedEqual;
        try std.testing.expect(gosub_pc < iterator_close_pc);
        try std.testing.expect(iterator_close_pc < return_pc);

        var storage: [64]Phase1ScopeEvent = undefined;
        const events = try tracePhase1ScopeEvents(fdPhase1Code(child), &storage);
        for (events) |event| {
            try std.testing.expect(!(event.kind == .leave and event.pc > gosub_pc and event.pc < return_pc));
        }
    }

    {
        var function = try parseRawStatement(&env, "try { { throw 1; } } catch (caught) {}");
        defer function.deinit(env.rt);
        const throw_pc = (try findPhase1Opcode(function.code, op.throw, 0)) orelse return error.TestExpectedEqual;
        var storage: [32]Phase1ScopeEvent = undefined;
        const events = try tracePhase1ScopeEvents(function.code, &storage);
        for (events) |event| {
            try std.testing.expect(!(event.kind == .leave and event.pc < throw_pc));
        }
    }
}

test "F10.1a FunctionDef: program root has var scope 0 and body scope 1" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    // js_new_function_def creates scope 0; JS_Eval immediately pushes the
    // program body before directives and declarations.
    try std.testing.expectEqual(@as(usize, 2), state.function_def.scopes.len);
    try std.testing.expectEqual(@as(i32, -1), state.function_def.scopes[0].parent);
    try std.testing.expectEqual(@as(i32, -1), state.function_def.scopes[0].first);
    try std.testing.expectEqual(@as(i32, 0), state.function_def.scopes[1].parent);
    try std.testing.expectEqual(@as(i32, 1), state.function_def.body_scope);
    try std.testing.expectEqual(@as(i32, 1), state.function_def.scope_level);
    try std.testing.expectEqual(@as(i32, 2), state.function_def.scope_count);
}

test "F10.1a FunctionDef: QuickJS root declaration rows keep body and block origins" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    const a_atom = try env.rt.internAtom("a");
    const b_atom = try env.rt.internAtom("b");
    const c_atom = try env.rt.internAtom("c");
    const d_atom = try env.rt.internAtom("d");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "var a; let b; { var c; let d; }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureScriptRoot(&state);

    try parser_core.parseProgramStatements(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    // Pinned QuickJS diagnostic dump: a/b/c are GLOBAL_DECL rows with the
    // exact declaration scope; only block-local d is a VarDef.
    try std.testing.expectEqual(@as(usize, 3), state.function_def.global_vars.len);
    try std.testing.expectEqual(a_atom, state.function_def.global_vars[0].var_name);
    try std.testing.expectEqual(@as(i32, 1), state.function_def.global_vars[0].scope_level);
    try std.testing.expectEqual(b_atom, state.function_def.global_vars[1].var_name);
    try std.testing.expect(state.function_def.global_vars[1].is_lexical);
    try std.testing.expectEqual(@as(i32, 1), state.function_def.global_vars[1].scope_level);
    try std.testing.expectEqual(c_atom, state.function_def.global_vars[2].var_name);
    try std.testing.expectEqual(@as(i32, 2), state.function_def.global_vars[2].scope_level);
    try std.testing.expectEqual(@as(usize, 1), state.function_def.vars.len);
    try std.testing.expectEqual(d_atom, state.function_def.vars[0].var_name);
    try std.testing.expectEqual(@as(i32, 2), state.function_def.vars[0].scope_level);
}

test "F10.1a FunctionDef: function vars retain parser origins without entering lexical chains" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "function f(p){ var x; { var y; let z; } let w; }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureScriptRoot(&state);

    try parser_core.parseProgramStatements(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    try std.testing.expectEqual(@as(usize, 1), state.function_def.child_list.len);
    const child = state.function_def.child_list[0];
    try std.testing.expectEqual(@as(i32, 1), child.body_scope);
    try std.testing.expectEqual(@as(usize, 3), child.scopes.len);
    try std.testing.expectEqual(@as(usize, 4), child.vars.len);

    const expected_names = [_][]const u8{ "x", "y", "z", "w" };
    for (child.vars, expected_names) |vd, expected| {
        try std.testing.expectEqualStrings(expected, env.rt.atoms.name(vd.var_name).?);
    }
    // VAR rows are scope-0 locals, but parser-time scope_next is their source
    // declaration scope. They are absent from scopes[0].first; z/w alone own
    // lexical links. Finalization later rebuilds runtime scope_next.
    try std.testing.expectEqual(@as(i32, 0), child.vars[0].scope_level);
    try std.testing.expectEqual(@as(i32, 1), child.vars[0].scope_next);
    try std.testing.expectEqual(@as(i32, 0), child.vars[1].scope_level);
    try std.testing.expectEqual(@as(i32, 2), child.vars[1].scope_next);
    try std.testing.expectEqual(@as(i32, -1), child.scopes[0].first);
    try std.testing.expectEqual(@as(i32, 2), child.vars[2].scope_level);
    try std.testing.expectEqual(@as(i32, 1), child.vars[3].scope_level);
}

test "F10.1a FunctionDef: every parsed function body has identity except class fields aggregator" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "const arrow = () => 1; class C { x = 1; }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureScriptRoot(&state);
    try parser_core.parseProgramStatements(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    var arrow: ?*function_def_mod.FunctionDef = null;
    var ctor: ?*function_def_mod.FunctionDef = null;
    var fields: ?*function_def_mod.FunctionDef = null;
    for (state.function_def.child_list) |child| {
        if (child.func_type == .arrow) arrow = child;
        if (child.func_type == .class_constructor or child.func_type == .derived_class_constructor) ctor = child;
        if (child.func_name == core.atom.ids.class_fields_init) fields = child;
    }
    const arrow_fd = arrow orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(i32, 1), arrow_fd.body_scope);
    try std.testing.expectEqual(@as(usize, 2), arrow_fd.scopes.len);
    const ctor_fd = ctor orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(i32, 1), ctor_fd.body_scope);
    try std.testing.expectEqual(@as(usize, 2), ctor_fd.scopes.len);
    const fields_fd = fields orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(i32, -1), fields_fd.body_scope);
    try std.testing.expectEqual(@as(usize, 1), fields_fd.scopes.len);
}

test "defineVar core matches pinned QuickJS declaration collision matrix" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_]struct { source: []const u8, fails: bool }{
        .{ .source = "function f(p){ let p; }", .fails = true },
        .{ .source = "function f(p){ { let p; } }", .fails = false },
        .{ .source = "function f(){ { var x; } let x; }", .fails = true },
        .{ .source = "function f(){ let x; { var x; } }", .fails = true },
        .{ .source = "function f(p){ var p; }", .fails = false },
        .{ .source = "function f(){ var x; var x; }", .fails = false },
        // ScriptBody early error (§16.1.1): a top-level function is a
        // VarDeclaredName, so it collides with a lexical in either order.
        // (Pinned QuickJS accepts the lexical-first order.)
        .{ .source = "let x; function x(){}", .fails = true },
        .{ .source = "function x(){}; let x;", .fails = true },
        .{ .source = "try{}catch(e){let e;}", .fails = true },
        .{ .source = "function f(){ try{}catch(e){ const e = 1; } }", .fails = true },
        .{ .source = "function f(){ try{}catch(e){ class e {} } }", .fails = true },
        .{ .source = "function f(){ try{}catch(e){ function e(){} } }", .fails = true },
        .{ .source = "function f(){ try{}catch(e){ var e; } }", .fails = false },
        .{ .source = "function f(){ try{}catch(e){ { let e; } } }", .fails = false },
        .{ .source = "function f(){ for (let x;;) { var x; } }", .fails = true },
        .{ .source = "function f(){ for (let x of []) { var x; } }", .fails = true },
        .{ .source = "function f(){ for (let x in {}) { var x; } }", .fails = true },
        .{ .source = "function f(){ for (let x;;) { { var x; } } }", .fails = true },
        .{ .source = "function f(){ for (let x;;) { { let x; } } }", .fails = false },
        .{ .source = "for (var x of []); let x;", .fails = true },
        .{ .source = "{ var x; } let x;", .fails = true },
        .{ .source = "var x; { let x; }", .fails = false },
    };
    for (cases) |case| {
        var parsed = try compileForTest(rt, case.source, .{ .mode = .script, .filename = "define-var-matrix.js" });
        defer parsed.deinit();
        try std.testing.expectEqual(case.fails, parsed.syntax_error != null);
    }
}

const declaration_index_padding_count = 65;

fn compilePaddedDeclarationIndexCase(
    rt: *core.JSRuntime,
    tail: []const u8,
    filename: []const u8,
) !bool {
    var source: ByteList = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "function indexedDeclarations(){");
    var declaration_buffer: [64]u8 = undefined;
    for (0..declaration_index_padding_count) |index| {
        const declaration = try std.fmt.bufPrint(
            &declaration_buffer,
            "const __declaration_index_pad_{d}=0;",
            .{index},
        );
        try source.appendSlice(std.testing.allocator, declaration);
    }
    try source.appendSlice(std.testing.allocator, tail);
    try source.append(std.testing.allocator, '}');

    var parsed = try compileForTest(rt, source.items, .{
        .mode = .script,
        .filename = filename,
    });
    defer parsed.deinit();
    return parsed.syntax_error != null;
}

test "parser declaration index preserves unique and duplicate same-scope lexical declarations" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    try std.testing.expect(!try compilePaddedDeclarationIndexCase(
        rt,
        "const tail = 1;",
        "declaration-index-unique.js",
    ));
    try std.testing.expect(try compilePaddedDeclarationIndexCase(
        rt,
        "const tail = 1; const tail = 2;",
        "declaration-index-duplicate.js",
    ));
}

test "parser declaration index preserves shadowing and catch plus two scopes" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    try std.testing.expect(!try compilePaddedDeclarationIndexCase(
        rt,
        "const shadowed = 1; { const shadowed = 2; }",
        "declaration-index-shadow.js",
    ));
    try std.testing.expect(try compilePaddedDeclarationIndexCase(
        rt,
        "try {} catch (caught) { const caught = 1; }",
        "declaration-index-catch-conflict.js",
    ));
    try std.testing.expect(!try compilePaddedDeclarationIndexCase(
        rt,
        "try {} catch (caught) { { const caught = 1; } }",
        "declaration-index-catch-shadow.js",
    ));
}

test "parser declaration index preserves function-var ancestor and sibling origins" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    try std.testing.expect(try compilePaddedDeclarationIndexCase(
        rt,
        "{ var ancestorConflict; } let ancestorConflict;",
        "declaration-index-function-var-ancestor.js",
    ));
    try std.testing.expect(!try compilePaddedDeclarationIndexCase(
        rt,
        "{ var siblingAllowed; } { let siblingAllowed; }",
        "declaration-index-function-var-sibling.js",
    ));
}

test "parser declaration index rebuilds after bypassed linked and function-var writers" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("declaration-index-bypass");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "");
    defer lex.deinit();
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    var padding_atoms: [declaration_index_padding_count]core.Atom = undefined;
    var initialized_atoms: usize = 0;
    var atom_buffer: [48]u8 = undefined;
    for (&padding_atoms, 0..) |*slot, index| {
        const atom_name = try std.fmt.bufPrint(&atom_buffer, "declaration_index_atom_{d}", .{index});
        slot.* = try env.rt.internAtom(atom_name);
        initialized_atoms += 1;
        _ = try parser_core.declarations.defineVar(&state, slot.*, .const_);
    }

    const linked_collision = try env.rt.internAtom("linked_collision");
    _ = try state.function_def.addScopeVar(
        linked_collision,
        .normal,
        state.scope_level,
        .{ .is_lexical = true, .is_const = true },
    );
    try std.testing.expectError(
        error.UnexpectedToken,
        parser_core.declarations.defineVar(&state, linked_collision, .const_),
    );

    const origin_collision = try env.rt.internAtom("origin_collision");
    _ = try state.function_def.appendVar(.{
        .var_name = origin_collision,
        .scope_level = 0,
        .scope_next = state.scope_level,
        .is_lexical = false,
        .is_const = false,
        .var_kind = .normal,
    });
    try std.testing.expectError(
        error.UnexpectedToken,
        parser_core.declarations.defineVar(&state, origin_collision, .const_),
    );
}

fn runParserDeclarationIndexOomRetry(
    cleanup_rt: *core.JSRuntime,
    fail_offset: usize,
) !bool {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const account = try runtime_owner.createAllocationTestRuntime(failing.allocator());
    defer account.destroy();
    var atoms = core.atom.AtomTable.init(account);
    defer atoms.deinit();

    const name = try atoms.internString("parser-declaration-index-oom");
    var lex = QjsLexer.init(failing.allocator(), &atoms, "");
    defer lex.deinit();
    var state = try ParseState.init(&lex, account, account.nativeAllocator(), account.nativeAllocator(), account.nativeAllocator(), account.nativeAllocator(), &atoms, name);
    defer state.deinit(cleanup_rt);

    var declaration_atoms: [declaration_index_padding_count]core.Atom = undefined;
    var initialized_atoms: usize = 0;
    var atom_buffer: [48]u8 = undefined;
    for (&declaration_atoms, 0..) |*slot, index| {
        const atom_name = try std.fmt.bufPrint(&atom_buffer, "oom_declaration_index_atom_{d}", .{index});
        slot.* = try atoms.internString(atom_name);
        initialized_atoms += 1;
    }
    for (declaration_atoms[0 .. declaration_index_padding_count - 1]) |atom_id| {
        _ = try parser_core.declarations.defineVar(&state, atom_id, .const_);
    }

    failing.fail_index = failing.alloc_index + fail_offset;
    const first_result = parser_core.declarations.defineVar(
        &state,
        declaration_atoms[declaration_index_padding_count - 1],
        .const_,
    );
    const failed = if (first_result) |_| false else |err| switch (err) {
        error.OutOfMemory => true,
        else => return err,
    };
    failing.fail_index = std.math.maxInt(usize);

    if (failed) {
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(
            @as(usize, declaration_index_padding_count - 1),
            state.function_def.vars.len,
        );
        _ = try parser_core.declarations.defineVar(
            &state,
            declaration_atoms[declaration_index_padding_count - 1],
            .const_,
        );
    } else {
        try std.testing.expect(!failing.has_induced_failure);
    }
    try std.testing.expectEqual(
        @as(usize, declaration_index_padding_count),
        state.function_def.vars.len,
    );
    return failed;
}

test "parser declaration index activation is retryable across allocation failures" {
    const cleanup_rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer cleanup_rt.destroy();

    var fail_offset: usize = 0;
    while (try runParserDeclarationIndexOomRetry(cleanup_rt, fail_offset)) {
        fail_offset += 1;
    }
    try std.testing.expect(fail_offset > 0);
}

test "F10.1a FunctionDef: empty ordinary block does not create a scope" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "{ }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    // QuickJS js_parse_block returns immediately for `{}` and does not call
    // push_scope/pop_scope. Empty ordinary blocks must not perturb scope
    // topology or later scope indices.
    try std.testing.expectEqual(@as(i32, 1), state.scope_level);
    try std.testing.expectEqual(@as(usize, 2), state.function_def.scopes.len);
}

test "F10.1a FunctionDef: non-empty ordinary block pushes and pops one scope" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "{ 0; }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    try std.testing.expectEqual(@as(i32, 1), state.scope_level);
    try std.testing.expectEqual(@as(usize, 3), state.function_def.scopes.len);
}

test "F10.1a FunctionDef: nested blocks build parent chain" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "{ let a; { let b; } }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    // After parsing: var scope 0 + body 1 + outer block 2 + inner block 3.
    try std.testing.expectEqual(@as(usize, 4), state.function_def.scopes.len);
    try std.testing.expectEqual(@as(i32, -1), state.function_def.scopes[0].parent);
    try std.testing.expectEqual(@as(i32, 0), state.function_def.scopes[1].parent);
    try std.testing.expectEqual(@as(i32, 1), state.function_def.scopes[2].parent);
    try std.testing.expectEqual(@as(i32, 2), state.function_def.scopes[3].parent);
    // Ordinary blocks pop back to the still-active program body.
    try std.testing.expectEqual(@as(i32, 1), state.scope_level);
}

test "F10.1a FunctionDef: nested scope inherits the visible lexical head" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    const outer_atom = try env.rt.internAtom("outer");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "{ let outer; { 0; } }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    try std.testing.expectEqual(@as(usize, 4), state.function_def.scopes.len);
    try std.testing.expectEqual(@as(usize, 1), state.function_def.vars.len);
    try std.testing.expectEqual(outer_atom, state.function_def.vars[0].var_name);
    // QuickJS push_scope copies fd->scope_first into the new scope. The inner
    // scope therefore starts at the outer lexical declaration even though it
    // declares no bindings of its own.
    try std.testing.expectEqual(@as(i32, 0), state.function_def.scopes[3].first);
}

test "F10.1a FunctionDef: let registers as lexical, non-const" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    const x_atom = try env.rt.internAtom("x");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "let x = 1;");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    try std.testing.expectEqual(@as(usize, 1), state.function_def.vars.len);
    const v = state.function_def.vars[0];
    try std.testing.expectEqual(x_atom, v.var_name);
    try std.testing.expectEqual(true, v.is_lexical);
    try std.testing.expectEqual(false, v.is_const);
    try std.testing.expectEqual(function_def_mod.VarKind.normal, v.var_kind);
    // The standalone low-level state is local, but its program body is still
    // the real scope 1 identity used by define_var.
    try std.testing.expectEqual(@as(i32, 1), v.scope_level);
}

test "F10.1a FunctionDef: const registers as lexical + const" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "const k = 42;");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    try std.testing.expectEqual(@as(usize, 1), state.function_def.vars.len);
    try std.testing.expectEqual(true, state.function_def.vars[0].is_lexical);
    try std.testing.expectEqual(true, state.function_def.vars[0].is_const);
}

test "F10.1a FunctionDef: top-level block var registers as global var" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "{ var v = 1; }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);
    test_entry.configureScriptRoot(&state);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    try std.testing.expectEqual(@as(usize, 0), state.function_def.vars.len);
    try std.testing.expectEqual(@as(usize, 1), state.function_def.global_vars.len);
    const v = state.function_def.global_vars[0];
    try std.testing.expectEqual(false, v.is_lexical);
    try std.testing.expectEqual(@as(i32, 2), v.scope_level);
}

test "F10.1a FunctionDef: let in nested block attaches to inner scope" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "{ let a; { let b; } }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    try std.testing.expectEqual(@as(usize, 2), state.function_def.vars.len);
    // Body scope is 1; `a` is in outer block 2 and `b` in inner block 3.
    try std.testing.expectEqual(@as(i32, 2), state.function_def.vars[0].scope_level);
    try std.testing.expectEqual(@as(i32, 3), state.function_def.vars[1].scope_level);
    try std.testing.expectEqual(@as(i32, 0), state.function_def.vars[1].scope_next);
}

test "F10.1a FunctionDef: simple catch binding keeps catch provenance" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    const caught_atom = try env.rt.internAtom("caught");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "try {} catch (caught) {}");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    var catch_var: ?function_def_mod.VarDef = null;
    for (state.function_def.vars) |vd| {
        if (vd.var_name == caught_atom) catch_var = vd;
    }
    try std.testing.expect(catch_var != null);
    const vd = catch_var.?;
    try std.testing.expectEqual(function_def_mod.VarKind.catch_, vd.var_kind);
    try std.testing.expect(!vd.is_lexical);
    try std.testing.expect(vd.scope_level > 0);
    try std.testing.expectEqual(@as(i32, 1), state.function_def.scopes[@intCast(vd.scope_level)].parent);
}

test "F10.1a FunctionDef: catch has binding wrapper and body scopes" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    const caught_atom = try env.rt.internAtom("caught");
    const body_atom = try env.rt.internAtom("body");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "try {} catch (caught) { let body; }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    var catch_scope: ?i32 = null;
    var body_scope: ?i32 = null;
    for (state.function_def.vars) |vd| {
        if (vd.var_name == caught_atom) catch_scope = vd.scope_level;
        if (vd.var_name == body_atom) body_scope = vd.scope_level;
    }
    try std.testing.expect(catch_scope != null);
    try std.testing.expect(body_scope != null);
    const wrapper_scope = state.function_def.scopes[@intCast(body_scope.?)].parent;
    try std.testing.expect(wrapper_scope >= 0);
    try std.testing.expectEqual(catch_scope.?, state.function_def.scopes[@intCast(wrapper_scope)].parent);
    try std.testing.expectEqual(@as(i32, 1), state.function_def.scopes[@intCast(catch_scope.?)].parent);
}

test "F10.1a FunctionDef: for-of lexical head owns one binding" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    const x_atom = try env.rt.internAtom("x");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "for (let x of [1]) { x; }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    var x_count: usize = 0;
    for (state.function_def.vars) |vd| {
        if (vd.var_name == x_atom) x_count += 1;
    }
    // QuickJS creates the head scope once and closes it between phases; it
    // never manufactures a second VarDef after evaluating the iterable.
    try std.testing.expectEqual(@as(usize, 1), x_count);

    const x_scope = state.function_def.vars[0].scope_level;
    const code = fdPhase1Code(&state.function_def);
    var enter_count: usize = 0;
    var leave_count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode_id = code[pc];
        const size = engine.bytecode.opcode.sizeOfPhase1(opcode_id);
        try std.testing.expect(size != 0);
        if ((opcode_id == op.enter_scope or opcode_id == op.leave_scope) and
            std.mem.readInt(u16, code[pc + 1 ..][0..2], .little) == x_scope)
        {
            if (opcode_id == op.enter_scope) enter_count += 1 else leave_count += 1;
        }
        pc += size;
    }
    try std.testing.expectEqual(@as(usize, 1), enter_count);
    try std.testing.expectEqual(@as(usize, 3), leave_count);
}

test "F10.1a FunctionDef: assignment for-of still owns a head scope" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "for (x of [1]) { x; }");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    // Scope 2 is the unconditional enumeration head beneath body scope 1;
    // the non-empty ordinary body is scope 3.
    try std.testing.expectEqual(@as(usize, 4), state.function_def.scopes.len);
    try std.testing.expectEqual(@as(i32, 1), state.function_def.scopes[2].parent);
    try std.testing.expectEqual(@as(i32, 2), state.function_def.scopes[3].parent);
}

test "F10.1a FunctionDef: if statement scopes only Annex B function clauses" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    inline for (.{
        .{ "if (true) 0; else 1;", 2 },
        .{ "if (true) function f() {} else function g() {}", 4 },
    }) |case| {
        var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, case[0]);
        var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
        defer state.deinit(env.rt);

        try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

        const scopes = state.function_def.scopes;
        try std.testing.expectEqual(@as(usize, case[1]), scopes.len);
        for (scopes[2..]) |scope| try std.testing.expectEqual(@as(i32, 1), scope.parent);
    }
}

test "F10.1a FunctionDef: classic for always owns a head scope" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "for (;;) break;");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    try std.testing.expectEqual(@as(usize, 3), state.function_def.scopes.len);
    try std.testing.expectEqual(@as(i32, 1), state.function_def.scopes[2].parent);
}

test "F10.1a FunctionDef: with scope emits its enter event" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "with ({}) 0;");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    const code = fdPhase1Code(&state.function_def);
    var enter_count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode_id = code[pc];
        const size = engine.bytecode.opcode.sizeOfPhase1(opcode_id);
        try std.testing.expect(size != 0);
        if (opcode_id == op.enter_scope and
            std.mem.readInt(u16, code[pc + 1 ..][0..2], .little) == 2)
        {
            enter_count += 1;
        }
        pc += size;
    }
    try std.testing.expectEqual(@as(usize, 1), enter_count);
}

test "F10.1a FunctionDef: class has name and private scopes" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    const class_atom = try env.rt.internAtom("C");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "class C {}");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseExpr(&state);

    try std.testing.expectEqual(@as(usize, 4), state.function_def.scopes.len);
    try std.testing.expectEqual(@as(i32, 1), state.function_def.scopes[2].parent);
    try std.testing.expectEqual(@as(i32, 2), state.function_def.scopes[3].parent);
    var class_scope: ?i32 = null;
    var fields_scope: ?i32 = null;
    for (state.function_def.vars) |vd| {
        if (vd.var_name == class_atom) class_scope = vd.scope_level;
        // Each class's binding is a fresh symbol described `<class_fields_init>`.
        if (env.rt.atoms.kind(vd.var_name) == .symbol and std.mem.eql(u8, env.rt.atoms.name(vd.var_name) orelse "", "<class_fields_init>")) fields_scope = vd.scope_level;
    }
    try std.testing.expectEqual(@as(i32, 2), class_scope orelse return error.TestExpectedEqual);
    try std.testing.expectEqual(@as(i32, 3), fields_scope orelse return error.TestExpectedEqual);
}

test "F10.1a FunctionDef: findVar locates by name" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    const x_atom = try env.rt.internAtom("x");
    const y_atom = try env.rt.internAtom("y");
    const z_atom = try env.rt.internAtom("z");

    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "let x; let y;");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });
    try parser_core.parseStatementOrDecl(&state, parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true });

    try std.testing.expectEqual(@as(i32, 0), state.function_def.findVar(x_atom));
    try std.testing.expectEqual(@as(i32, 1), state.function_def.findVar(y_atom));
    try std.testing.expectEqual(@as(i32, -1), state.function_def.findVar(z_atom));
}

test "F10.1b Nested function: cur_func stack management" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    // Parse a nested function expression: (function() { (function() {}) })
    // Note: using function expressions which are allowed in expression contexts
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "(function() { (function() {}) })");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseExpr(&state);

    // Verify that the cur_func stack is empty after parsing (back to root)
    try std.testing.expectEqual(@as(usize, 0), state.cur_func_stack.len);

    // Verify that nested functions were created on the stack during parsing
    // (We can't directly verify the stack state during parsing, but we can
    // verify that the parsing completed without errors and the stack was
    // properly cleaned up)
}

test "nested function declarations fit the QuickJS native parser stack budget" {
    const depth = 250;
    var source: ByteList = .empty;
    defer source.deinit(std.testing.allocator);
    try source.ensureTotalCapacity(std.testing.allocator, depth * ("function f(){".len + 1) + "return 1;".len);
    for (0..depth) |_| try source.appendSlice(std.testing.allocator, "function f(){");
    try source.appendSlice(std.testing.allocator, "return 1;");
    for (0..depth) |_| try source.append(std.testing.allocator, '}');

    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    rt.stack.captureNativeTop();

    var parsed = try compileForTest(rt, source.items, .{
        .mode = .script,
        .filename = "nested-functions.js",
    });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
}

test "function expressions preserve closure operands across constant index 255" {
    var source: ByteList = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "const functions = [");
    for (0..257) |index| {
        if (index != 0) try source.append(std.testing.allocator, ',');
        try source.appendSlice(std.testing.allocator, "() => 0");
    }
    try source.appendSlice(std.testing.allocator, "]; functions[256]();");

    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, source.items, .{
        .mode = .script,
        .filename = "wide-function-expression.js",
    });
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    var saw_255 = false;
    var saw_256 = false;
    var pc: usize = 0;
    while (pc < parsed.byteCode().len) {
        const opcode_id = parsed.byteCode()[pc];
        if (semanticOpcodeForTest(opcode_id) == op.fclosure) {
            const index = readConstIndexAtOpcode(parsed.byteCode(), pc);
            saw_255 = saw_255 or index == 255;
            saw_256 = saw_256 or index == 256;
        }
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        try std.testing.expect(size != 0);
        pc += size;
    }
    try std.testing.expect(saw_255);
    try std.testing.expect(saw_256);
}

test "QuickJS hoist metadata keeps only the final body local function initializer" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "function outer(){ function f(){ return 1; } function f(){ return 2; } return f(); }",
        .{ .mode = .script, .filename = "duplicate-local-function.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outer") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), countFunctionClosures(outer.byteCode()));

    var pc: usize = 0;
    while (pc < outer.byteCode().len) {
        const opcode_id = outer.byteCode()[pc];
        if (opcode_id == op.fclosure or opcode_id == op.fclosure8) {
            try std.testing.expectEqual(@as(u32, 1), readConstIndexAtOpcode(outer.byteCode(), pc));
            return;
        }
        pc += engine.bytecode.opcode.sizeOf(opcode_id);
    }
    return error.TestExpectedEqual;
}

test "QuickJS hoist metadata keeps only the final parameter function initializer" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "function outer(f){ function f(){ return 1; } function f(){ return 2; } return f(); }",
        .{ .mode = .script, .filename = "duplicate-parameter-function.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outer") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), countFunctionClosures(outer.byteCode()));

    var pc: usize = 0;
    while (pc < outer.byteCode().len) {
        const opcode_id = outer.byteCode()[pc];
        if (opcode_id == op.fclosure or opcode_id == op.fclosure8) {
            try std.testing.expectEqual(@as(u32, 1), readConstIndexAtOpcode(outer.byteCode(), pc));
            return;
        }
        pc += engine.bytecode.opcode.sizeOf(opcode_id);
    }
    return error.TestExpectedEqual;
}

test "QuickJS block function metadata does not also use the body prologue fallback" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    // The parameter collision suppresses Annex B's outer var mirror, leaving
    // a lexical block function. QuickJS constructs it once at OP_enter_scope
    // and retains the declaration-position fclosure/drop pair; it does not
    // also initialize the block binding in instantiate_hoisted_definitions.
    var parsed = try compileForTest(
        rt,
        "function outer(f){ { function f(){} } }",
        .{ .mode = .script, .filename = "block-function-parameter-collision.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outer") orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 2), countFunctionClosures(outer.byteCode()));
}

test "QuickJS final linkage rebuild includes implicit arguments by scope level" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "function outer(){ var prior; return arguments; }",
        .{ .mode = .script, .filename = "arguments-pseudo-binding.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outer") orelse
        return error.TestExpectedEqual;
    for (outer.varDefs()) |vd| {
        if (!std.mem.eql(u8, rt.atoms.name(vd.var_name) orelse "", "arguments")) continue;
        // add_arguments_var is outside the parser's ordinary scope list, but
        // js_create_function rebuilds final scope_next from every VarDef's
        // scope_level. The later arguments row therefore links to `prior`.
        try std.testing.expectEqual(@as(i32, 0), vd.scope_next);
        return;
    }
    return error.TestExpectedEqual;
}

test "QuickJS add_eval_variables stages pseudo locals in VarDef append order" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "(function named(a = eval('')) { eval(''); return () => [this, new.target, arguments, named]; });",
        .{ .mode = .script, .filename = "eval-pseudo-vardef-order.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const named = findFunctionConstantNamed(&parsed, rt, "named") orelse
        return error.TestExpectedEqual;
    const expected_names = [_][]const u8{
        "a",
        "<var>",
        "<arg_var>",
        "this",
        "new.target",
        "arguments",
        "arguments",
        "named",
    };
    try std.testing.expectEqual(expected_names.len, named.varDefs().len);
    for (expected_names, named.varDefs()) |expected, vd| {
        try std.testing.expectEqualStrings(expected, rt.atoms.name(vd.var_name) orelse "");
    }

    // js_create_function rebuilds the parsed VarDefs first, then
    // add_eval_variables appends these unscoped add_var rows. QuickJS's
    // zero-initialized scope_next is metadata only: none of these rows is
    // inserted into scopes[].first.
    try std.testing.expectEqualSlices(i32, &.{ 0, 0, 0, 0, 0 }, &.{
        named.varDefs()[1].scope_next,
        named.varDefs()[2].scope_next,
        named.varDefs()[3].scope_next,
        named.varDefs()[4].scope_next,
        named.varDefs()[5].scope_next,
    });
    try std.testing.expect(named.varDefs()[6].hasScope());
    try std.testing.expectEqual(@as(i32, 0), named.varDefs()[6].scope_next);
    try std.testing.expect(named.varDefs()[6].isLexical());
    try std.testing.expectEqual(function_def.VarKind.function_name, named.varDefs()[7].varKind());

    // VarDef append order is intentionally different from resolve_labels'
    // prologue order. Preserve QuickJS's home/active/new-target/this/arguments/
    // function-name/var-object ordering contract instead of replaying VarDefs.
    var special_subtypes: [5]u8 = undefined;
    var special_count: usize = 0;
    var pc: usize = 0;
    while (pc < named.byteCode().len) {
        const opcode_id = named.byteCode()[pc];
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        try std.testing.expect(size > 0 and pc + size <= named.byteCode().len);
        if (opcode_id == op.special_object) {
            try std.testing.expect(special_count < special_subtypes.len);
            special_subtypes[special_count] = named.byteCode()[pc + 1];
            special_count += 1;
        }
        pc += size;
    }
    try std.testing.expectEqual(special_subtypes.len, special_count);
    try std.testing.expectEqualSlices(u8, &.{ 3, 0, 2, 5, 5 }, &special_subtypes);
}

test "QuickJS direct eval arguments pseudo is distinct from a simple formal" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "(function shadow(arguments) { eval(''); return arguments; });",
        .{ .mode = .script, .filename = "eval-arguments-formal.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const shadow = findFunctionConstantNamed(&parsed, rt, "shadow") orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), shadow.argVarDefs().len);
    try std.testing.expectEqualStrings(
        "arguments",
        rt.atoms.name(shadow.argVarDefs()[0].var_name) orelse "",
    );

    const expected_names = [_][]const u8{
        "<var>",
        "this",
        "new.target",
        "arguments",
        "shadow",
    };
    try std.testing.expectEqual(expected_names.len, shadow.varDefs().len);
    for (expected_names, shadow.varDefs(), 0..) |expected, vd, index| {
        try std.testing.expectEqualStrings(expected, rt.atoms.name(vd.var_name) orelse "");
        _ = index;
        try std.testing.expectEqual(@as(i32, 0), vd.scope_next);
    }
}

test "QuickJS entry contract carries grammar while bindings live in vardefs" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var script = try compileForTest(
        rt,
        "function ordinary() { return [this, arguments]; }",
        .{ .mode = .script, .filename = "entry-contract-script.js" },
    );
    defer script.deinit();
    try std.testing.expect(script.syntax_error == null);
    try std.testing.expect(script.isGlobalVar());
    try std.testing.expect(script.entryContract().arguments_allowed);

    const ordinary = findFunctionConstantNamed(&script, rt, "ordinary") orelse
        return error.TestExpectedEqual;
    try std.testing.expect(ordinary.argumentsAllowed());
    try std.testing.expect(varDefNamed(ordinary, rt, "arguments") != null);
    try std.testing.expect(varDefNamed(ordinary, rt, "this") != null);

    var global_eval = try compileForTest(
        rt,
        "",
        .{
            .mode = .eval_direct,
            .filename = "entry-contract-global-eval.js",
            .eval_global_var_bindings = true,
            .eval_allows_new_target = true,
            .eval_allows_super_call = true,
            .eval_allows_super_property = true,
            .eval_arguments_allowed = true,
        },
    );
    defer global_eval.deinit();
    try std.testing.expect(global_eval.syntax_error == null);
    const entry = global_eval.entryContract();
    try std.testing.expect(global_eval.isGlobalVar());
    try std.testing.expect(entry.new_target_allowed);
    try std.testing.expect(entry.super_call_allowed);
    try std.testing.expect(entry.super_allowed);
    try std.testing.expect(entry.arguments_allowed);

    var strict_eval = try compileForTest(
        rt,
        "'use strict';",
        .{
            .mode = .eval_direct,
            .filename = "entry-contract-strict-eval.js",
            .eval_global_var_bindings = true,
        },
    );
    defer strict_eval.deinit();
    try std.testing.expect(strict_eval.syntax_error == null);
    try std.testing.expect(!strict_eval.isGlobalVar());

    var module = try compileForTest(
        rt,
        "",
        .{ .mode = .module, .filename = "entry-contract-module.js" },
    );
    defer module.deinit();
    try std.testing.expect(module.syntax_error == null);
    try std.testing.expect(module.isGlobalVar());
}

test "QuickJS parameter expression scope initializes lexical TDZ on entry" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "function later(a = eval(\"b\"), b = 1) {}",
        .{ .mode = .script, .filename = "parameter-scope-entry.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const later = findFunctionConstantNamed(&parsed, rt, "later") orelse
        return error.TestExpectedEqual;
    // qjs OP_enter_scope(ARG_SCOPE_INDEX) lowers both parameter lexical
    // bindings before evaluating the first default. The synthetic lexical
    // `arguments` cell is deliberately excluded from this initialization.
    try std.testing.expectEqual(
        @as(usize, 2),
        countOpcode(later.byteCode(), op.set_loc_uninitialized),
    );
}

test "QuickJS global declaration carriers precede child finalization" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "var x = 1; function read(){ return x; }",
        .{ .mode = .script, .filename = "global-carrier-order.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    var x_ref: ?u16 = null;
    for (parsed.closureVars(), 0..) |cv, idx| {
        const name = rt.atoms.name(cv.var_name) orelse "";
        if (std.mem.eql(u8, name, "x")) {
            try std.testing.expectEqual(function_def.ClosureType.global_decl, cv.closureType());
            try std.testing.expect(!cv.isLexical());
            x_ref = @intCast(idx);
        }
    }
    const read = findFunctionConstantNamed(&parsed, rt, "read") orelse return error.TestExpectedEqual;
    var found_child_carrier = false;
    for (read.closureVar()) |cv| {
        if (!std.mem.eql(u8, rt.atoms.name(cv.var_name) orelse "", "x")) continue;
        try std.testing.expectEqual(function_def.ClosureType.global_ref, cv.closureType());
        try std.testing.expectEqual(x_ref orelse return error.TestExpectedEqual, cv.var_idx);
        found_child_carrier = true;
    }
    try std.testing.expect(found_child_carrier);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(read.byteCode(), op.get_var));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(read.byteCode(), op.get_var_ref));
}

test "dynamic global writes keep put_var distinct from plain var-ref stores" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\var initializedCell = 0;
        \\globalThis.dynamicCell = 0;
        \\function writeInitialized(value) { initializedCell = value; }
        \\function writeDynamic(value) { dynamicCell = value; }
        \\function makeLocalWriter() {
        \\  let localCell = 0;
        \\  return function writeLocal(value) { localCell = value; };
        \\}
    ,
        .{ .mode = .script, .filename = "dynamic-global-put-consumers.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    var initialized_parent_idx: ?u16 = null;
    var dynamic_parent_idx: ?u16 = null;
    for (parsed.closureVars(), 0..) |cv, idx| {
        const name = rt.atoms.name(cv.var_name) orelse "";
        if (std.mem.eql(u8, name, "initializedCell")) {
            try std.testing.expectEqual(function_def.ClosureType.global_decl, cv.closureType());
            initialized_parent_idx = @intCast(idx);
        } else if (std.mem.eql(u8, name, "dynamicCell")) {
            try std.testing.expectEqual(function_def.ClosureType.global, cv.closureType());
            dynamic_parent_idx = @intCast(idx);
        }
    }

    const global_cases = [_]struct {
        function_name: []const u8,
        binding_name: []const u8,
        parent_idx: u16,
    }{
        .{
            .function_name = "writeInitialized",
            .binding_name = "initializedCell",
            .parent_idx = initialized_parent_idx orelse return error.TestExpectedEqual,
        },
        .{
            .function_name = "writeDynamic",
            .binding_name = "dynamicCell",
            .parent_idx = dynamic_parent_idx orelse return error.TestExpectedEqual,
        },
    };
    for (global_cases) |case| {
        const writer = findFunctionConstantNamed(&parsed, rt, case.function_name) orelse
            return error.TestExpectedEqual;
        try expectSemanticOpcodeSequence(writer.byteCode(), &.{
            op.get_arg,
            op.dup,
            op.put_var,
            op.return_undef,
        });
        try std.testing.expectEqual(@as(usize, 1), writer.closureVar().len);
        const capture = writer.closureVar()[0];
        try std.testing.expectEqual(function_def.ClosureType.global_ref, capture.closureType());
        try std.testing.expectEqual(case.parent_idx, capture.var_idx);
        try std.testing.expectEqualStrings(case.binding_name, rt.atoms.name(capture.var_name) orelse "");
        const put_pc = firstOpcodeOffset(writer.byteCode(), op.put_var) orelse
            return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(u16, 0), readU16AtOpcode(writer.byteCode(), put_pc));
    }

    const make_local = findFunctionConstantNamed(&parsed, rt, "makeLocalWriter") orelse
        return error.TestExpectedEqual;
    const local_writer = findFunctionConstantNamed(make_local, rt, "writeLocal") orelse
        return error.TestExpectedEqual;
    try expectSemanticOpcodeSequence(local_writer.byteCode(), &.{
        op.get_arg,
        op.dup,
        op.put_var_ref_check,
        op.return_undef,
    });
    try std.testing.expectEqual(@as(usize, 0), countOpcode(local_writer.byteCode(), op.put_var));
}

test "QuickJS open binding indices follow child capture demand order" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    // The child resolves `arg` before `local`. qjs finalizes the child first;
    // its two get_closure_var/capture_var events therefore assign arg=0 and
    // local=1 in the parent. This deliberately distinguishes provenance from
    // both locals-first grouping and an unconditional args-first policy.
    var parsed = try compileForTest(
        rt,
        \\function outerArgFirst(arg) { let local = 1; return function inner() { return arg + local; }; }
        \\function outerLocalFirst(arg) { let local = 1; return function inner() { return local + arg; }; }
    ,
        .{ .mode = .script, .filename = "capture-event-order.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outerArgFirst") orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u16, 2), outer.openVarRefCount());
    try std.testing.expectEqual(@as(usize, 1), outer.argVarDefs().len);
    try std.testing.expectEqual(@as(u16, 0), outer.argVarDefs()[0].var_ref_idx);

    var found_local = false;
    for (outer.varDefs()) |vd| {
        if (!std.mem.eql(u8, rt.atoms.name(vd.var_name) orelse "", "local")) continue;
        try std.testing.expect(vd.isCaptured());
        try std.testing.expectEqual(@as(u16, 1), vd.var_ref_idx);
        found_local = true;
    }
    try std.testing.expect(found_local);

    // Reverse only the child's first-use order. A fixed args-first policy
    // would keep the previous indices and fail this half.
    const local_first = findFunctionConstantNamed(&parsed, rt, "outerLocalFirst") orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u16, 2), local_first.openVarRefCount());
    try std.testing.expectEqual(@as(u16, 1), local_first.argVarDefs()[0].var_ref_idx);
    var found_local_first = false;
    for (local_first.varDefs()) |vd| {
        if (!std.mem.eql(u8, rt.atoms.name(vd.var_name) orelse "", "local")) continue;
        try std.testing.expect(vd.isCaptured());
        try std.testing.expectEqual(@as(u16, 0), vd.var_ref_idx);
        found_local_first = true;
    }
    try std.testing.expect(found_local_first);
}

test "dead scope refs do not capture across a live merge" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\function outer() {
        \\  let x;
        \\  function inner(flag) {
        \\    if (flag) {
        \\      return;
        \\      x;
        \\    }
        \\    return;
        \\  }
        \\  return inner;
        \\}
    ,
        .{ .mode = .script, .filename = "dead-scope-capture.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outer") orelse
        return error.TestExpectedEqual;
    const inner = findFunctionConstantNamed(outer, rt, "inner") orelse
        return error.TestExpectedEqual;

    try std.testing.expectEqual(@as(usize, 0), inner.closureVar().len);
    try std.testing.expectEqual(@as(u16, 0), outer.openVarRefCount());
    try std.testing.expectEqual(@as(usize, 0), countOpcode(inner.byteCode(), op.get_var_ref));

    var found_x = false;
    for (outer.varDefs()) |vd| {
        if (!std.mem.eql(u8, rt.atoms.name(vd.var_name) orelse "", "x")) continue;
        try std.testing.expect(!vd.isCaptured());
        found_x = true;
    }
    try std.testing.expect(found_x);
}

test "QuickJS postorder capture topology records exact forwarding rows" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "function outer(x) { return function middle() { return function inner() { return x; }; }; }",
        .{ .mode = .script, .filename = "postorder-capture-forwarding.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outer") orelse
        return error.TestExpectedEqual;
    const middle = middle: {
        for (outer.cpoolSlice()) |value| {
            const child = functionBytecodeFromValue(value) orelse continue;
            if (std.mem.eql(u8, rt.atoms.name(child.func_name) orelse "", "middle")) break :middle child;
        }
        return error.TestExpectedEqual;
    };
    const inner = inner: {
        for (middle.cpoolSlice()) |value| {
            const child = functionBytecodeFromValue(value) orelse continue;
            if (std.mem.eql(u8, rt.atoms.name(child.func_name) orelse "", "inner")) break :inner child;
        }
        return error.TestExpectedEqual;
    };

    try std.testing.expectEqual(@as(usize, 1), middle.closureVar().len);
    try std.testing.expectEqual(function_def.ClosureType.arg, middle.closureVar()[0].closureType());
    try std.testing.expectEqual(@as(u16, 0), middle.closureVar()[0].var_idx);
    try std.testing.expectEqual(@as(usize, 1), inner.closureVar().len);
    try std.testing.expectEqual(function_def.ClosureType.ref, inner.closureVar()[0].closureType());
    try std.testing.expectEqual(@as(u16, 0), inner.closureVar()[0].var_idx);
    try std.testing.expect(!@hasField(engine.bytecode.function_bytecode.BytecodeClosureVar, "source_depth"));
}

test "QuickJS postorder capture topology follows lexical scope order" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\function outer() {
        \\  let target;
        \\  { let x = 1; target = function inner() { return x; }; }
        \\  let x = 2;
        \\  return target;
        \\}
    ,
        .{ .mode = .script, .filename = "postorder-lexical-capture-order.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outer") orelse
        return error.TestExpectedEqual;
    const inner = inner: {
        for (outer.cpoolSlice()) |value| {
            const child = functionBytecodeFromValue(value) orelse continue;
            if (std.mem.eql(u8, rt.atoms.name(child.func_name) orelse "", "inner")) break :inner child;
        }
        return error.TestExpectedEqual;
    };

    try std.testing.expectEqual(@as(usize, 1), inner.closureVar().len);
    try std.testing.expectEqualStrings("x", rt.atoms.name(inner.closureVar()[0].var_name) orelse "");
    try std.testing.expectEqual(function_def.ClosureType.local, inner.closureVar()[0].closureType());
    try std.testing.expectEqual(@as(u16, 1), inner.closureVar()[0].var_idx);
}

test "QuickJS direct eval capture prefix preserves shadowed binding identities" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\function outer(x) {
        \\  { let x = 1; function middle() { eval(""); return x; } return middle; }
        \\}
    ,
        .{ .mode = .script, .filename = "direct-eval-shadowed-prefix.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outer") orelse
        return error.TestExpectedEqual;
    const middle = middle: {
        for (outer.cpoolSlice()) |value| {
            const child = functionBytecodeFromValue(value) orelse continue;
            if (std.mem.eql(u8, rt.atoms.name(child.func_name) orelse "", "middle")) break :middle child;
        }
        return error.TestExpectedEqual;
    };

    // qjs get_closure_var deduplicates by (closure_type,var_idx), never by
    // name. The block lexical `x` is the first visible row and the outer
    // parameter `x` remains a distinct later row for direct-eval seeding.
    var x_count: usize = 0;
    var x_types: [2]function_def.ClosureType = undefined;
    for (middle.closureVar()) |cv| {
        if (!std.mem.eql(u8, rt.atoms.name(cv.var_name) orelse "", "x")) continue;
        if (x_count >= x_types.len) return error.TestExpectedEqual;
        x_types[x_count] = cv.closureType();
        x_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), x_count);
    try std.testing.expectEqual(function_def.ClosureType.local, x_types[0]);
    try std.testing.expectEqual(function_def.ClosureType.arg, x_types[1]);
}

test "QuickJS direct eval capture prefix follows lexical scope order" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\function outer() {
        \\  let target;
        \\  { let x = 1; target = function inner() { return eval("x"); }; }
        \\  let x = 2;
        \\  return target;
        \\}
    ,
        .{ .mode = .script, .filename = "direct-eval-lexical-capture-order.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outer") orelse
        return error.TestExpectedEqual;
    const inner = inner: {
        for (outer.cpoolSlice()) |value| {
            const child = functionBytecodeFromValue(value) orelse continue;
            if (std.mem.eql(u8, rt.atoms.name(child.func_name) orelse "", "inner")) break :inner child;
        }
        return error.TestExpectedEqual;
    };

    // qjs rebuilds scope_next before add_eval_variables. The inner block's x
    // must precede the later-declared outer x even though its VarDef index is
    // smaller.
    try std.testing.expect(inner.closureVar().len >= 2);
    for (inner.closureVar()[0..2]) |cv| {
        try std.testing.expectEqualStrings("x", rt.atoms.name(cv.var_name) orelse "");
        try std.testing.expectEqual(function_def.ClosureType.local, cv.closureType());
    }
    try std.testing.expectEqual(@as(u16, 1), inner.closureVar()[0].var_idx);
    try std.testing.expectEqual(@as(u16, 2), inner.closureVar()[1].var_idx);
}

test "QuickJS eval prefix is stable before descendant capture demand" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\function outer(a, b) {
        \\  return function () { eval(""); return function () { return b; }; };
        \\}
    ,
        .{ .mode = .script, .filename = "eval-prefix-before-child-demand.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outer") orelse
        return error.TestExpectedEqual;
    const middle = middle: {
        for (outer.cpoolSlice()) |value| {
            if (functionBytecodeFromValue(value)) |child| break :middle child;
        }
        return error.TestExpectedEqual;
    };

    // add_eval_variables constructs this fixed prefix before any child is
    // finalized, parameters last first (the last of duplicate names is the
    // binding eval must see). The inner function's first use of `b`
    // therefore cannot reorder it.
    const expected = [_][]const u8{ "b", "a", "eval" };
    try std.testing.expectEqual(expected.len, middle.closureVar().len);
    for (middle.closureVar(), expected) |cv, expected_name| {
        try std.testing.expectEqualStrings(expected_name, rt.atoms.name(cv.var_name) orelse "");
    }
}

test "QuickJS eval root appends child and own ordinary globals after declarations" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "var declared; (() => childOnly); print; rootOnly;",
        .{ .mode = .script, .filename = "postorder-global-topology.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const expected_names = [_][]const u8{ "declared", "childOnly", "print", "rootOnly" };
    const expected_types = [_]function_def.ClosureType{ .global_decl, .global, .global, .global };
    try std.testing.expectEqual(expected_names.len, parsed.closureVars().len);
    for (parsed.closureVars(), expected_names, expected_types) |cv, expected_name, expected_type| {
        try std.testing.expectEqualStrings(expected_name, rt.atoms.name(cv.var_name) orelse "");
        try std.testing.expectEqual(expected_type, cv.closureType());
    }

    const child = child: {
        for (parsed.constants()) |value| {
            if (functionBytecodeFromValue(value)) |candidate| break :child candidate;
        }
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqual(@as(usize, 1), child.closureVar().len);
    try std.testing.expectEqual(function_def.ClosureType.global_ref, child.closureVar()[0].closureType());
    try std.testing.expectEqual(@as(u16, 1), child.closureVar()[0].var_idx);
}

test "final eval operands address compact vardef chains" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "(function scoped(a = eval('')) { { let inner = 1; eval('inner'); } });",
        .{ .mode = .script, .filename = "eval-vardef-chain.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const function = findFunctionConstantNamed(&parsed, rt, "scoped") orelse
        return error.TestExpectedEqual;
    var operands: [2]u16 = undefined;
    var operand_count: usize = 0;
    var pc: usize = 0;
    while (pc < function.byteCode().len) {
        const opcode_id = function.byteCode()[pc];
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        try std.testing.expect(size > 0 and pc + size <= function.byteCode().len);
        if (opcode_id == op.eval) {
            try std.testing.expect(operand_count < operands.len);
            operands[operand_count] = std.mem.readInt(u16, function.byteCode()[pc + 3 ..][0..2], .little);
            operand_count += 1;
        }
        pc += size;
    }
    try std.testing.expectEqual(operands.len, operand_count);

    const Chain = struct {
        fn end(vardefs: []const engine.bytecode.function_bytecode.BytecodeVarDef, head: i32) !i32 {
            var index = head;
            var visited: usize = 0;
            while (index >= 0) {
                if (@as(usize, @intCast(index)) >= vardefs.len or visited >= vardefs.len) return error.TestUnexpectedResult;
                visited += 1;
                index = vardefs[@intCast(index)].scope_next;
            }
            return index;
        }

        fn containsName(
            runtime: *core.JSRuntime,
            vardefs: []const engine.bytecode.function_bytecode.BytecodeVarDef,
            head: i32,
            expected: []const u8,
        ) !bool {
            var index = head;
            var visited: usize = 0;
            while (index >= 0) {
                if (@as(usize, @intCast(index)) >= vardefs.len or visited >= vardefs.len) return error.TestUnexpectedResult;
                visited += 1;
                const vd = vardefs[@intCast(index)];
                if (std.mem.eql(u8, runtime.atoms.name(vd.var_name) orelse "", expected)) return true;
                index = vd.scope_next;
            }
            return false;
        }
    };

    const parameter_head = @as(i32, operands[0] & 0x7fff) + engine.bytecode.function_bytecode.arg_scope_end;
    const body_head = @as(i32, operands[1] & 0x7fff) + engine.bytecode.function_bytecode.arg_scope_end;
    try std.testing.expectEqual(engine.bytecode.function_bytecode.arg_scope_end, try Chain.end(function.varDefs(), parameter_head));
    try std.testing.expectEqual(@as(i32, -1), try Chain.end(function.varDefs(), body_head));
    try std.testing.expect(!(try Chain.containsName(rt, function.varDefs(), parameter_head, "inner")));
    try std.testing.expect(try Chain.containsName(rt, function.varDefs(), body_head, "inner"));
    // The former zjs-only parameter flag occupied 0x4000. Parameter scope is
    // now represented solely by the ARG_SCOPE_END chain terminator.
    try std.testing.expectEqual(@as(u16, 0), operands[0] & 0x4000);
}

test "final eval marker is combined and belongs only to the eval unit" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var script = try compileForTest(rt, "1;", .{ .mode = .script, .filename = "script.js" });
    defer script.deinit();
    try std.testing.expect(script.syntax_error == null);
    try std.testing.expect(!script.isDirectOrIndirectEval());

    var direct = try compileForTest(rt, "1;", .{ .mode = .eval_direct, .filename = "<eval>" });
    defer direct.deinit();
    try std.testing.expect(direct.syntax_error == null);
    try std.testing.expect(direct.isDirectOrIndirectEval());

    var indirect = try compileForTest(
        rt,
        "function nested() {}",
        .{ .mode = .eval_indirect, .filename = "<eval>" },
    );
    defer indirect.deinit();
    try std.testing.expect(indirect.syntax_error == null);
    try std.testing.expect(indirect.isDirectOrIndirectEval());
    const nested = findFunctionConstantNamed(&indirect, rt, "nested") orelse
        return error.TestExpectedEqual;
    try std.testing.expect(!nested.isDirectOrIndirectEval());
}

test "direct eval capture hints preserve the former parameter flag bit as scope data" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var source = ByteList.empty;
    defer source.deinit(std.testing.allocator);
    for (0..0x4000) |_| try source.appendSlice(std.testing.allocator, "{}");
    try source.appendSlice(
        std.testing.allocator,
        "{ let highScopeEvalBinding = 1; eval('highScopeEvalBinding'); }",
    );

    var parsed = try compileForTest(
        rt,
        source.items,
        .{ .mode = .script, .filename = "high-scope-eval.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    var binding_index: ?u16 = null;
    for (parsed.varDefs(), 0..) |vd, idx| {
        if (!std.mem.eql(u8, rt.atoms.name(vd.var_name) orelse "", "highScopeEvalBinding")) continue;
        try std.testing.expect(vd.isCaptured());
        binding_index = @intCast(idx);
        break;
    }
    const expected_index = binding_index orelse return error.TestExpectedEqual;

    var found_refresh = false;
    var pc: usize = 0;
    while (pc < parsed.byteCode().len) {
        const opcode_id = parsed.byteCode()[pc];
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        try std.testing.expect(size > 0 and pc + size <= parsed.byteCode().len);
        if (opcode_id == op.close_loc and
            std.mem.readInt(u16, parsed.byteCode()[pc + 1 ..][0..2], .little) == expected_index)
        {
            found_refresh = true;
            break;
        }
        pc += size;
    }
    try std.testing.expect(found_refresh);
}

test "QuickJS direct eval captures only loop bindings live at the call site" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var after_loop = try compileForTest(
        rt,
        "for (let i = 0; i < 1; i++) {} eval('typeof i');",
        .{ .mode = .script, .filename = "eval-after-loop.js" },
    );
    defer after_loop.deinit();
    try std.testing.expect(after_loop.syntax_error == null);
    for (after_loop.varDefs()) |vd| {
        if (!std.mem.eql(u8, rt.atoms.name(vd.var_name) orelse "", "i")) continue;
        try std.testing.expect(!vd.isCaptured());
        try std.testing.expectEqual(@as(u16, 0), vd.var_ref_idx);
    }

    var in_loop = try compileForTest(
        rt,
        "for (let i = 0; i < 1; i++) { eval('i'); }",
        .{ .mode = .script, .filename = "eval-in-loop.js" },
    );
    defer in_loop.deinit();
    try std.testing.expect(in_loop.syntax_error == null);
    var found_captured_i = false;
    for (in_loop.varDefs()) |vd| {
        if (!std.mem.eql(u8, rt.atoms.name(vd.var_name) orelse "", "i")) continue;
        try std.testing.expect(vd.isCaptured());
        try std.testing.expect(vd.var_ref_idx < in_loop.openVarRefCount());
        found_captured_i = true;
    }
    try std.testing.expect(found_captured_i);
}

test "QuickJS class private direct eval has complete capture events" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\class C {
        \\  #x = 7;
        \\  good() { return eval("this.#x"); }
        \\}
    ,
        .{ .mode = .script, .filename = "private-direct-eval.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
}

test "QuickJS module closure order keeps all imports before global declarations" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "import * as a from 'a'; let y; import * as b from 'b'; var w;",
        .{ .mode = .module, .filename = "module-closure-order.mjs" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const expected_names = [_][]const u8{ "a", "b", "y", "w" };
    const expected_types = [_]function_def.ClosureType{ .module_decl, .module_decl, .module_decl, .module_decl };
    try std.testing.expectEqual(expected_names.len, parsed.closureVars().len);
    for (parsed.closureVars(), expected_names, expected_types) |cv, expected_name, expected_type| {
        try std.testing.expectEqualStrings(expected_name, rt.atoms.name(cv.var_name) orelse "");
        try std.testing.expectEqual(expected_type, cv.closureType());
    }
    try std.testing.expect(parsed.closureVars()[0].isConst());
    try std.testing.expect(parsed.closureVars()[1].isConst());
    try std.testing.expect(parsed.closureVars()[2].isLexical());
    try std.testing.expect(!parsed.closureVars()[3].isLexical());
}

test "QuickJS module declarations append without parser closure remapping" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "import * as ns from 'm'; const {a: aa, b} = {}; let [c] = []; class C {} export default function() {} (() => aa); root;",
        .{ .mode = .module, .filename = "module-declaration-construction.mjs" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    // qjs add_import creates the fixed prefix, add_global_variables appends
    // GlobalVar rows in declaration order, and only then post-order lookup
    // appends the unresolved ordinary global.
    const expected_names = [_][]const u8{ "ns", "aa", "b", "c", "C", "*default*", "root" };
    const expected_types = [_]function_def.ClosureType{
        .module_decl,
        .module_decl,
        .module_decl,
        .module_decl,
        .module_decl,
        .module_decl,
        .global,
    };
    try std.testing.expectEqual(expected_names.len, parsed.closureVars().len);
    for (parsed.closureVars(), expected_names, expected_types) |cv, expected_name, expected_type| {
        try std.testing.expectEqualStrings(expected_name, rt.atoms.name(cv.var_name) orelse "");
        try std.testing.expectEqual(expected_type, cv.closureType());
    }
    try std.testing.expect(parsed.closureVars()[0].isConst());
    try std.testing.expect(parsed.closureVars()[1].isConst());
    try std.testing.expect(parsed.closureVars()[2].isConst());
    try std.testing.expect(!parsed.closureVars()[3].isConst());
    try std.testing.expect(parsed.closureVars()[4].isLexical());
    try std.testing.expect(!parsed.closureVars()[5].isLexical());
    try std.testing.expectEqual(function_def.VarKind.global_function_decl, parsed.closureVars()[5].varKind());

    // Top-level destructuring targets are declaration cells, not same-name
    // staging locals that later need synchronizing into a closure placeholder.
    for (parsed.varDefs()) |vd| {
        const name = rt.atoms.name(vd.var_name) orelse continue;
        try std.testing.expect(!std.mem.eql(u8, name, "aa"));
        try std.testing.expect(!std.mem.eql(u8, name, "b"));
        try std.testing.expect(!std.mem.eql(u8, name, "c"));
    }

    const arrow = arrow: {
        for (parsed.constants()) |value| {
            const child = functionBytecodeFromValue(value) orelse continue;
            if (child.closureVar().len != 1) continue;
            if (std.mem.eql(u8, rt.atoms.name(child.closureVar()[0].var_name) orelse "", "aa")) break :arrow child;
        }
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqual(function_def.ClosureType.ref, arrow.closureVar()[0].closureType());
    try std.testing.expectEqual(@as(u16, 1), arrow.closureVar()[0].var_idx);

    // The anonymous default function carries GlobalVar row 5 until
    // add_global_variables assigns its final closure index.
    var found_default_init = false;
    var pc: usize = 0;
    while (pc < parsed.byteCode().len) {
        const op_id = parsed.byteCode()[pc];
        const size = engine.bytecode.opcode.sizeOf(op_id);
        try std.testing.expect(size != 0 and pc + size <= parsed.byteCode().len);
        if (op_id == op.put_var_ref and readU16AtOpcode(parsed.byteCode(), pc) == 5) {
            found_default_init = true;
        }
        pc += size;
    }
    try std.testing.expect(found_default_init);
}

test "QuickJS parent module declarations exist before child direct-eval seeding" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\export let moduleDirectEvalBinding = 37;
        \\export function readModuleBindingByEval() {
        \\  return eval("moduleDirectEvalBinding");
        \\}
    ,
        .{ .mode = .module, .filename = "module-direct-eval-capture-order.mjs" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const child = findFunctionConstantNamed(&parsed, rt, "readModuleBindingByEval") orelse
        return error.TestExpectedEqual;

    // js_create_function constructs the parent's MODULE_DECL rows before it
    // recursively creates children. add_eval_variables in the child therefore
    // seeds both live module cells, in parent-table order, before resolving the
    // explicit `eval` lookup.
    try std.testing.expect(child.closureVar().len >= 3);
    const expected_names = [_][]const u8{ "moduleDirectEvalBinding", "readModuleBindingByEval", "eval" };
    const expected_types = [_]function_def.ClosureType{ .ref, .ref, .global_ref };
    const expected_indices = [_]u16{ 0, 1, 2 };
    for (child.closureVar()[0..3], expected_names, expected_types, expected_indices) |cv, expected_name, expected_type, expected_index| {
        try std.testing.expectEqualStrings(expected_name, rt.atoms.name(cv.var_name) orelse "");
        try std.testing.expectEqual(expected_type, cv.closureType());
        try std.testing.expectEqual(expected_index, cv.var_idx);
    }
}

test "QuickJS module instantiation guard separates function hoists from the body" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "function f() {} f();",
        .{ .mode = .module, .filename = "module-instantiation-guard.mjs" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    // qjs instantiate_hoisted_definitions emits this exact control boundary:
    // link calls the module function with `this === true`, while evaluation
    // calls it with undefined and branches directly to the body. Besides
    // sharing one construction path, the return is a hard boundary that keeps
    // put_var_ref + body-leading get_var_ref from folding into set_var_ref.
    const code = parsed.byteCode();
    var pc: usize = 0;
    try expectSemanticOpcodeAt(code, pc, op.push_this);
    pc += engine.bytecode.opcode.sizeOf(code[pc]);
    const branch_pc = pc;
    try expectSemanticOpcodeAt(code, branch_pc, op.if_false);
    const body_pc = labelTargetAtOpcode(code, branch_pc) orelse return error.TestExpectedEqual;
    pc += engine.bytecode.opcode.sizeOf(code[pc]);
    try expectSemanticOpcodeAt(code, pc, op.fclosure);
    try std.testing.expectEqual(@as(u32, 0), readConstIndexAtOpcode(code, pc));
    pc += engine.bytecode.opcode.sizeOf(code[pc]);
    try expectSemanticOpcodeAt(code, pc, op.put_var_ref);
    try std.testing.expectEqual(@as(u16, 0), slotIndexAtOpcode(code, pc).?);
    pc += engine.bytecode.opcode.sizeOf(code[pc]);
    try expectSemanticOpcodeAt(code, pc, op.return_undef);
    pc += engine.bytecode.opcode.sizeOf(code[pc]);
    try std.testing.expectEqual(pc, body_pc);
    try expectSemanticOpcodeAt(code, body_pc, op.get_var_ref);
    try std.testing.expectEqual(@as(u16, 0), slotIndexAtOpcode(code, body_pc).?);
}

test "QuickJS module instantiation guard excludes frame lexical preparation" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "0; { let blockLocal = 1; blockLocal; }",
        .{ .mode = .module, .filename = "module-instantiation-lexical-boundary.mjs" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    // instantiate_hoisted_definitions closes its link-only branch before the
    // body OP_enter_scope processing.  Link execution with `this === true`
    // must therefore never prepare a frame-local TDZ slot belonging to the
    // evaluation invocation.
    const body_pc = try moduleBodyStart(parsed.byteCode());
    try std.testing.expectEqual(@as(usize, 0), countOpcode(parsed.byteCode()[0..body_pc], op.set_loc_uninitialized));
    try std.testing.expect(countOpcode(parsed.byteCode()[body_pc..], op.set_loc_uninitialized) > 0);
}

test "QuickJS module callback captures keep parent declaration indices" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt,
        \\let resolveAwaited;
        \\const awaited = new Promise((resolve) => resolveAwaited = resolve);
        \\const actual = [];
        \\awaited.then(() => actual.push("before"));
        \\Promise.resolve().then(() => {
        \\  awaited.then(() => actual.push("after"));
        \\  resolveAwaited();
        \\});
        \\await awaited;
        \\actual.push("module");
        \\Promise.resolve().then(() => print(actual.join(",")));
    , .{ .mode = .module, .filename = "module-callback-captures.mjs" });
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const callback = callback: {
        for (parsed.constants()) |value| {
            const child = functionBytecodeFromValue(value) orelse continue;
            if (child.closureVar().len == 3) break :callback child;
        }
        return error.TestExpectedEqual;
    };
    const expected_names = [_][]const u8{ "actual", "awaited", "resolveAwaited" };
    const expected_parent_indices = [_]u16{ 2, 1, 0 };
    try std.testing.expectEqual(expected_names.len, callback.closureVar().len);
    for (callback.closureVar(), expected_names, expected_parent_indices) |cv, expected_name, expected_parent_idx| {
        try std.testing.expectEqualStrings(expected_name, rt.atoms.name(cv.var_name) orelse "");
        try std.testing.expectEqual(function_def.ClosureType.ref, cv.closureType());
        try std.testing.expectEqual(expected_parent_idx, cv.var_idx);
    }
}

test "QuickJS global eval capture stays distinct from appended declaration carrier" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const x_atom = try rt.internAtom("x");
    const seed = [_]parser.EvalClosureSeed{.{
        .var_name = x_atom,
        .closure_type = .global,
        .var_idx = 0,
    }};
    var parsed = try compileForTest(rt, "var x;", .{
        .mode = .eval_indirect,
        .filename = "<eval>",
        .eval_closure_seed = &seed,
    });
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    try std.testing.expectEqual(@as(usize, 2), parsed.closureVars().len);
    try std.testing.expectEqual(function_def.ClosureType.global, parsed.closureVars()[0].closureType());
    try std.testing.expectEqual(function_def.ClosureType.global_decl, parsed.closureVars()[1].closureType());
    try std.testing.expectEqual(x_atom, parsed.closureVars()[0].var_name);
    try std.testing.expectEqual(x_atom, parsed.closureVars()[1].var_name);
}

test "QuickJS script global functions publish from bytecode through the first declaration carrier" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "function f(){ return 1; } function f(){ return 2; } f;",
        .{ .mode = .script, .filename = "duplicate-global-function.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    var f_decl_count: usize = 0;
    var first_f_ref: ?u16 = null;
    for (parsed.closureVars(), 0..) |cv, idx| {
        if (!std.mem.eql(u8, rt.atoms.name(cv.var_name) orelse "", "f")) continue;
        try std.testing.expectEqual(function_def.ClosureType.global_decl, cv.closureType());
        try std.testing.expect(!cv.isLexical());
        if (first_f_ref == null) first_f_ref = @intCast(idx);
        f_decl_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), f_decl_count);

    var pc: usize = 0;
    for (0..2) |constant_index| {
        try std.testing.expect(pc < parsed.byteCode().len);
        try expectSemanticOpcodeAt(parsed.byteCode(), pc, op.fclosure);
        try std.testing.expectEqual(@as(u32, @intCast(constant_index)), readConstIndexAtOpcode(parsed.byteCode(), pc));
        pc += engine.bytecode.opcode.sizeOf(parsed.byteCode()[pc]);
        const expected_ref = first_f_ref orelse return error.TestExpectedEqual;
        try expectSemanticOpcodeAt(parsed.byteCode(), pc, op.put_var_ref);
        try std.testing.expectEqual(expected_ref, slotIndexAtOpcode(parsed.byteCode(), pc).?);
        pc += engine.bytecode.opcode.sizeOf(parsed.byteCode()[pc]);
    }
    try std.testing.expect(countVarOpcodeForAtom(&parsed, op.get_var, parsed.closureVars()[first_f_ref.?].var_name) > 0);
    try std.testing.expectEqual(@as(usize, 0), countSemanticOpcode(parsed.byteCode()[pc..], op.get_var_ref));
}

test "QuickJS direct eval hoist target walk distinguishes closure var-object and lexical conflict" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const f_atom = try rt.internAtom("f");
    const closure_seed = [_]parser.EvalClosureSeed{
        .{ .var_name = f_atom, .closure_type = .arg, .var_idx = 0, .var_kind = .normal },
        .{ .var_name = atom.ids.var_object, .closure_type = .local, .var_idx = 1, .var_kind = .normal },
    };
    var closure_target = try compileForTest(rt, "function f(){ return 1; }", .{
        .mode = .eval_direct,
        .filename = "<eval>",
        .eval_closure_seed = &closure_seed,
    });
    defer closure_target.deinit();
    try std.testing.expect(closure_target.syntax_error == null);
    try expectSemanticOpcodeAt(closure_target.byteCode(), 0, op.fclosure);
    const closure_put_pc = engine.bytecode.opcode.sizeOf(closure_target.byteCode()[0]);
    try expectSemanticOpcodeAt(closure_target.byteCode(), closure_put_pc, op.put_var_ref);
    try std.testing.expectEqual(@as(u16, 0), slotIndexAtOpcode(closure_target.byteCode(), closure_put_pc).?);
    try std.testing.expectEqual(@as(usize, 0), countOpcode(closure_target.byteCode(), op.define_field));

    const var_object_seed = [_]parser.EvalClosureSeed{
        .{ .var_name = atom.ids.var_object, .closure_type = .local, .var_idx = 0, .var_kind = .normal },
    };
    var var_object_target = try compileForTest(rt, "function f(){ return 1; }", .{
        .mode = .eval_direct,
        .filename = "<eval>",
        .eval_closure_seed = &var_object_seed,
    });
    defer var_object_target.deinit();
    try std.testing.expect(var_object_target.syntax_error == null);
    try expectSemanticOpcodeAt(var_object_target.byteCode(), 0, op.get_var_ref);
    try std.testing.expectEqual(@as(u16, 0), slotIndexAtOpcode(var_object_target.byteCode(), 0).?);
    try std.testing.expectEqual(@as(usize, 1), countFunctionClosures(var_object_target.byteCode()));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(var_object_target.byteCode(), op.define_field));

    const lexical_seed = [_]parser.EvalClosureSeed{
        .{ .var_name = f_atom, .closure_type = .local, .var_idx = 0, .is_lexical = true, .var_kind = .normal },
        .{ .var_name = atom.ids.var_object, .closure_type = .local, .var_idx = 1, .var_kind = .normal },
    };
    var lexical_conflict = try compileForTest(rt, "function f(){}", .{
        .mode = .eval_direct,
        .filename = "<eval>",
        .eval_closure_seed = &lexical_seed,
    });
    defer lexical_conflict.deinit();
    try std.testing.expect(lexical_conflict.syntax_error == null);
    try std.testing.expectEqual(op.throw_error, lexical_conflict.byteCode()[0]);
    try std.testing.expectEqual(@as(usize, 0), countFunctionClosures(lexical_conflict.byteCode()));
}

test "F10.1c Nested function: bytecode dual-buffering" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");

    // Parse a nested function expression: (function() { 42 })
    var lex = QjsLexer.init(std.testing.allocator, env.rt.atoms, "(function() { 42 })");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try parser_core.parseExpr(&state);

    // This is the unresolved phase-1 stream. Its temporary opcode ids overlap
    // the final short-opcode range, so it must use the phase-1 decoder.
    const root_code = fdPhase1Code(&state.function_def);
    try std.testing.expect((try findPhase1Opcode(root_code, op.fclosure, 0)) != null);

    try std.testing.expectEqual(@as(usize, 1), state.function_def.child_list.len);
    const child = state.function_def.child_list[0];
    try std.testing.expect(child.parent_cpool_idx != null);
    try expectOpcode(fdPhase1Code(child), op.push_i32);
    try expectOpcode(fdPhase1Code(child), op.return_undef);
}

test "TS: Class Constructor Parameter Properties" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSStatement(&env,
        \\class Point {
        \\    constructor(public x, readonly y) {
        \\    }
        \\}
    );
    defer bytecode.deinit(env.rt);
    try std.testing.expect(bytecode.constants.values.len > 0);
}

test "TS: Enum Declarations" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSStatement(&env,
        \\enum Direction {
        \\    Up,
        \\    Down = 2,
        \\    Left,
        \\    Right = "Right"
        \\}
    );
    defer bytecode.deinit(env.rt);
    try expectOpcode(bytecode.code, op.put_field);
    try expectOpcode(bytecode.code, op.put_array_el);
}

test "TS: Const Enum Declarations Lower As Runtime Enums" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSStatement(&env,
        \\const enum Direction {
        \\    Up,
        \\    Down = 2
        \\}
    );
    defer bytecode.deinit(env.rt);
    try expectOpcode(bytecode.code, op.put_field);
    try expectOpcode(bytecode.code, op.put_array_el);
}

test "TS: Nested Generic Greater Tokens" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSProgram(&env,
        \\type K = string;
        \\type V = number;
        \\type K2 = string;
        \\function id<T>(value: any): any { return value; }
        \\const a: Promise<Array<number>> = null;
        \\const b: Map<string, Array<number>> = new Map();
        \\const c: Record<string, Array<number>> = {};
        \\const d: Map<K, Map<K2, V>> = new Map();
        \\const e = id<Map<K, V>>(new Map());
        \\const f: Array<number>[] = [];
        \\const shift = 8 >> 1;
        \\const ge = 3 >= 2;
    );
    defer bytecode.deinit(env.rt);
    try std.testing.expect(bytecode.code.len > 0);
}

test "TS: Const Type Parameters" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSProgram(&env,
        \\function f<const T>(x: T): T { return x; }
        \\class Box<const T> {
        \\    value: T;
        \\    constructor(value: T) { this.value = value; }
        \\}
    );
    defer bytecode.deinit(env.rt);
    try std.testing.expect(bytecode.code.len > 0);
}

test "TS: Function Overload Signatures Are Skipped" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSProgram(&env,
        \\function g(x: number): number;
        \\function g(x: string): string;
        \\function g(x: any): any { return x; }
    );
    defer bytecode.deinit(env.rt);
    try std.testing.expectEqual(@as(usize, 1), countFunctionClosures(bytecode.code));
    try std.testing.expectEqual(@as(usize, 1), countPutVarRefStores(bytecode.code));
    try std.testing.expectEqual(@as(usize, 1), globalDeclarationClosureCount(&bytecode));
    const g_decl = globalDeclarationClosureNamed(&bytecode, env.rt, "g") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(function_def.VarKind.global_function_decl, g_decl.varKind());
    try std.testing.expectEqual(@as(usize, 1), bytecode.constants.values.len);
    const child = findFunctionConstantNamed(&bytecode, env.rt, "g") orelse return error.TestExpectedEqual;
    try expectAtomName(&env, child.func_name, "g");
}

test "TS: Class Method Overload Signatures Are Skipped" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSProgram(&env,
        \\class S {
        \\    process(x: number): string;
        \\    process(x: string): number;
        \\    process(x: any): any { return x; }
        \\}
        \\new S().process(1);
    );
    defer bytecode.deinit(env.rt);
    try std.testing.expect(bytecode.code.len > 0);
}

test "TS: Generic Arrow Type Parameters Are Skipped" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSProgram(&env,
        \\const f = <T,>(x: T): T => x;
        \\const id = <T, U>(a: T, b: U): T => a;
        \\const a = f(7);
        \\const b = id(1, "x");
        \\const c = 1 < 2;
    );
    defer bytecode.deinit(env.rt);
    try std.testing.expect(bytecode.code.len > 0);
}

test "TS: Inline Object Type Parameter Constraints Are Skipped" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSProgram(&env,
        \\function foo<U extends { x: number }>(u: U) { return u.x; }
        \\class C<T extends { id: string }> {
        \\    value: T;
        \\    constructor(value: T) { this.value = value; }
        \\}
        \\foo({ x: 9 });
    );
    defer bytecode.deinit(env.rt);
    try std.testing.expect(bytecode.code.len > 0);
}

test "TS: decorators and import = require are rejected with a clear message" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var decorated = try compileForTest(rt,
        \\class Before {}
        \\@sealed
        \\class C {}
    , .{ .mode = .script, .filename = "decorator.ts" });
    defer decorated.deinit();
    const decorator_error = decorated.syntax_error orelse return error.TestExpectedSyntaxError;
    try std.testing.expectEqual(@as(u32, 2), decorator_error.position.line);
    try std.testing.expect(std.mem.indexOf(u8, decorator_error.message, "decorators are not supported") != null);

    var import_equals = try compileForTest(rt, "import X = require(\"x\");", .{ .mode = .module, .filename = "alias.ts" });
    defer import_equals.deinit();
    const import_error = import_equals.syntax_error orelse return error.TestExpectedSyntaxError;
    try std.testing.expect(std.mem.indexOf(u8, import_error.message, "not supported") != null);

    var jsx = try compileForTest(rt, "const a = 1;", .{ .mode = .script, .filename = "view.tsx" });
    defer jsx.deinit();
    const jsx_error = jsx.syntax_error orelse return error.TestExpectedSyntaxError;
    try std.testing.expect(std.mem.indexOf(u8, jsx_error.message, "JSX") != null);
}

test "TS: Namespaces" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSStatement(&env,
        \\namespace Outer {
        \\    export namespace Inner {
        \\        export const x = 1;
        \\        export function foo() {}
        \\        export class Bar {}
        \\    }
        \\}
    );
    defer bytecode.deinit(env.rt);
    try std.testing.expect(bytecode.code.len > 0);
}

test "TS: Nested Constructor Block Parameter Re-emission" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSStatement(&env,
        \\class Base {
        \\    constructor(public x) {
        \\        this.x = 10;
        \\        {
        \\            const y = 20;
        \\        }
        \\    }
        \\}
    );
    defer bytecode.deinit(env.rt);
    try std.testing.expect(bytecode.code.len > 0);
}

test "TS: Derived Constructor Parameter Properties post-super" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSStatement(&env,
        \\class Derived extends Base {
        \\    constructor(public y) {
        \\        super(1);
        \\    }
        \\}
    );
    defer bytecode.deinit(env.rt);
    try std.testing.expect(bytecode.code.len > 0);
}

test "TS: Namespace Scope Isolation" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSStatement(&env,
        \\namespace N {
        \\    var w = 1;
        \\    export function f() {}
        \\}
    );
    defer bytecode.deinit(env.rt);
    try std.testing.expect(bytecode.code.len > 0);
}

test "TS: Dotted Namespaces" {
    var env = try ParserTestEnv.init();
    defer env.deinit();
    var bytecode = try parseTSStatement(&env,
        \\namespace A.B {
        \\    export const x = 42;
        \\}
    );
    defer bytecode.deinit(env.rt);
    try std.testing.expect(bytecode.code.len > 0);
}

test "TS: Strict Enum Constant Expression Rejection" {
    var env = try ParserTestEnv.init();
    defer env.deinit();

    // 1. Valid enum declaration with positive/negative numbers and string literals
    var valid_bytecode = try parseTSStatement(&env,
        \\enum Direction {
        \\    Up = 1,
        \\    Down = -2,
        \\    Left = "Left"
        \\}
    );
    defer valid_bytecode.deinit(env.rt);
    try std.testing.expect(valid_bytecode.code.len > 0);

    // 2. Constant expressions fold like tsc; a runtime expression is also
    // accepted, but the member after a string or computed one needs its own
    // initializer.
    var folded_bytecode = try parseTSStatement(&env,
        \\enum Direction {
        \\    Up = 10 - 8,
        \\    Down = Up << 1,
        \\    Left = someRuntimeValue()
        \\}
    );
    defer folded_bytecode.deinit(env.rt);
    try std.testing.expect(folded_bytecode.code.len > 0);

    const invalid_res = parseTSStatement(&env,
        \\enum Direction {
        \\    Up = "up",
        \\    Down
        \\}
    );
    try std.testing.expectError(error.UnexpectedToken, invalid_res);
}

// ================== INTEGRATION TESTS ==================

fn countCalls(code: []const u8) usize {
    return countOpcode(code, qop.call) +
        countOpcode(code, qop.call0) +
        countOpcode(code, qop.call1) +
        countOpcode(code, qop.call2) +
        countOpcode(code, qop.call3);
}

fn countFunctionClosures(code: []const u8) usize {
    return countOpcode(code, qop.fclosure) + countOpcode(code, qop.fclosure8);
}

test "try finally parses one shared finalizer body for every abrupt exit" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt,
        \\function outer(kind) {
        \\  outerLoop: while (true) {
        \\    try {
        \\      if (kind === 0) return 0;
        \\      if (kind === 1) break outerLoop;
        \\      if (kind === 2) continue outerLoop;
        \\      throw kind;
        \\    } catch (error) {
        \\      if (kind === 3) return error;
        \\      if (kind === 4) continue outerLoop;
        \\      break outerLoop;
        \\    } finally {
        \\      sink.singleFinalizerAtom = function singleFinalizerChild() { return 1; };
        \\    }
        \\  }
        \\}
    , .{ .mode = .script, .filename = "single-finalizer-body.js" });
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outer") orelse
        return error.TestExpectedEqual;

    var finalizer_child_count: usize = 0;
    for (outer.cpoolSlice()) |value| {
        const child = functionBytecodeFromValue(value) orelse continue;
        if (std.mem.eql(u8, rt.atoms.name(child.func_name) orelse "", "singleFinalizerChild")) {
            finalizer_child_count += 1;
        }
    }

    var finalizer_atom_count: usize = 0;
    var atom_it = outer.atomOperandIterator();
    while (atom_it.next()) |atom_id| {
        if (std.mem.eql(u8, rt.atoms.name(atom_id) orelse "", "singleFinalizerAtom")) {
            finalizer_atom_count += 1;
        }
    }

    // Every normal/throw/return/break/continue edge calls one shared body.
    // The body's child, constant-pool entry, atom-bearing store, code and ret
    // therefore occur once even though several gosub sites target it.
    try std.testing.expect(countOpcode(outer.byteCode(), qop.gosub) >= 4);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(outer.byteCode(), qop.ret));
    try std.testing.expectEqual(@as(usize, 1), countFunctionClosures(outer.byteCode()));
    try std.testing.expectEqual(@as(usize, 1), finalizer_child_count);
    try std.testing.expectEqual(@as(usize, 1), finalizer_atom_count);
}

test "try catch fixed topology removes calls to its empty finalizer" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "function noFinally(value) { try { if (value) return 1; throw 2; } catch (error) { return error; } }",
        .{ .mode = .script, .filename = "empty-finalizer.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const function = findFunctionConstantNamed(&parsed, rt, "noFinally") orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), countOpcode(function.byteCode(), qop.gosub));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(function.byteCode(), qop.ret));
}

test "empty finally producer reaches the phase2 and phase3 cascade" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "function emptyFinally(value) { try { if (value) return 1; } finally {} }",
        .{ .mode = .script, .filename = "empty-syntactic-finalizer.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const function = findFunctionConstantNamed(&parsed, rt, "emptyFinally") orelse
        return error.TestExpectedEqual;
    try expectSemanticOpcodeSequence(function.byteCode(), &.{
        qop.@"catch",
        qop.get_arg,
        qop.if_false,
        qop.push_i32,
        qop.nip_catch,
        qop.@"return",
        qop.drop,
        qop.return_undef,
        qop.throw,
    });
    try std.testing.expectEqual(@as(usize, 1), countIntegerPushValue(function.byteCode(), 1));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(function.byteCode(), qop.undefined));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(function.byteCode(), qop.gosub));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(function.byteCode(), qop.ret));
}

fn functionBytecodeHasKind(fb: *const engine.bytecode.FunctionBytecode, kind: function_def.FunctionKind) bool {
    if (fb.functionKind() == kind) return true;
    for (fb.cpoolSlice()) |value| {
        if (functionBytecodeFromValue(value)) |child| {
            if (functionBytecodeHasKind(child, kind)) return true;
        }
    }
    return false;
}

fn functionBytecodeHasClosure(
    rt: *core.JSRuntime,
    fb: *const engine.bytecode.FunctionBytecode,
    name: []const u8,
    closure_type: function_def.ClosureType,
) bool {
    for (fb.closureVar()) |cv| {
        if (cv.closureType() == closure_type and std.mem.eql(u8, rt.atoms.name(cv.var_name) orelse "", name)) return true;
    }
    for (fb.cpoolSlice()) |value| {
        if (functionBytecodeFromValue(value)) |child| {
            if (functionBytecodeHasClosure(rt, child, name, closure_type)) return true;
        }
    }
    return false;
}

fn findFunctionBytecodeCapturingAtom(
    fb: *const engine.bytecode.FunctionBytecode,
    atom_id: core.Atom,
) ?*const engine.bytecode.FunctionBytecode {
    for (fb.closureVar()) |capture| {
        if (capture.var_name == atom_id) return fb;
    }
    for (fb.cpoolSlice()) |value| {
        if (functionBytecodeFromValue(value)) |child| {
            if (findFunctionBytecodeCapturingAtom(child, atom_id)) |capturing_function| {
                return capturing_function;
            }
        }
    }
    return null;
}

fn findFunctionCapturingAtom(
    function: anytype,
    atom_id: core.Atom,
) ?*const engine.bytecode.FunctionBytecode {
    for (rootConstants(function)) |value| {
        if (functionBytecodeFromValue(value)) |fb| {
            if (findFunctionBytecodeCapturingAtom(fb, atom_id)) |capturing_function| {
                return capturing_function;
            }
        }
    }
    return null;
}

fn functionHasClosure(
    rt: *core.JSRuntime,
    function: anytype,
    name: []const u8,
    closure_type: function_def.ClosureType,
) bool {
    for (rootConstants(function)) |value| {
        if (functionBytecodeFromValue(value)) |fb| {
            if (functionBytecodeHasClosure(rt, fb, name, closure_type)) return true;
        }
    }
    return false;
}

fn expectFunctionClosureRecursive(
    rt: *core.JSRuntime,
    function: anytype,
    name: []const u8,
    closure_type: function_def.ClosureType,
) !void {
    try std.testing.expect(functionHasClosure(rt, function, name, closure_type));
}

fn functionHasKind(function: anytype, kind: function_def.FunctionKind) bool {
    for (rootConstants(function)) |value| {
        if (functionBytecodeFromValue(value)) |fb| {
            if (functionBytecodeHasKind(fb, kind)) return true;
        }
    }
    return false;
}

fn expectFunctionKindRecursive(function: anytype, kind: function_def.FunctionKind) !void {
    try std.testing.expect(functionHasKind(function, kind));
}

test "arrow lexical this and new.target are ordinary closure captures" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "function outer() { return () => [this, new.target]; } outer;",
        .{ .mode = .script },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const arrow = findFunctionCapturingAtom(&parsed, core.atom.ids.new_target) orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqual(function_def.FunctionKind.normal, arrow.functionKind());
    try std.testing.expect(!arrow.hasPrototype());
    var captured_this = false;
    var captured_new_target = false;
    for (arrow.closureVar()) |capture| {
        captured_this = captured_this or capture.var_name == core.atom.ids.this_;
        captured_new_target = captured_new_target or capture.var_name == core.atom.ids.new_target;
    }
    try std.testing.expect(captured_this);
    try std.testing.expect(captured_new_target);
    try std.testing.expectEqual(@as(usize, 0), countOpcode(arrow.byteCode(), qop.push_this));
}

test "arrow super property captures lexical this through an ordinary cell" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "class Base { method() {} } class Derived extends Base { make() { return () => super.method(); } }",
        .{ .mode = .script },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const arrow = findFunctionCapturingAtom(&parsed, core.atom.ids.home_object) orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqual(function_def.FunctionKind.normal, arrow.functionKind());
    try std.testing.expect(!arrow.hasPrototype());
    var captured_this = false;
    var captured_home_object = false;
    for (arrow.closureVar()) |capture| {
        captured_this = captured_this or capture.var_name == core.atom.ids.this_;
        captured_home_object = captured_home_object or capture.var_name == core.atom.ids.home_object;
    }
    try std.testing.expect(captured_this);
    try std.testing.expect(captured_home_object);
    try std.testing.expectEqual(@as(usize, 0), countOpcode(arrow.byteCode(), qop.push_this));
}

test "arrow super call captures active constructor state through ordinary cells" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "class Base {} class Derived extends Base { constructor() { return (() => super())(); } }",
        .{ .mode = .script },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const arrow = findFunctionCapturingAtom(&parsed, core.atom.ids.this_active_func) orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqual(function_def.FunctionKind.normal, arrow.functionKind());
    try std.testing.expect(!arrow.hasPrototype());
    var captured_this = false;
    var captured_active_function = false;
    var captured_new_target = false;
    for (arrow.closureVar()) |capture| {
        captured_this = captured_this or capture.var_name == core.atom.ids.this_;
        captured_active_function = captured_active_function or capture.var_name == core.atom.ids.this_active_func;
        captured_new_target = captured_new_target or capture.var_name == core.atom.ids.new_target;
    }
    try std.testing.expect(captured_this);
    try std.testing.expect(captured_active_function);
    try std.testing.expect(captured_new_target);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(arrow.byteCode(), qop.get_super));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(arrow.byteCode(), qop.push_this));
}

fn expectAtomOperandName(rt: *core.JSRuntime, function: anytype, expected: []const u8) !void {
    const code = rootCode(function);
    var pc: usize = 0;
    while (pc < code.len) {
        const op_id = code[pc];
        const size = engine.bytecode.opcode.sizeOf(op_id);
        if (size == 0 or pc + size > code.len) break;
        switch (engine.bytecode.opcode.formatOf(op_id)) {
            .atom, .atom_u8, .atom_cache_u8, .atom_u16, .atom_label_u8, .atom_label_u16 => {
                const atom_id = atom.Atom.fromRaw(std.mem.readInt(u32, code[pc + 1 ..][0..4], .little));
                if (rt.atoms.name(atom_id)) |name| {
                    if (std.mem.eql(u8, name, expected)) return;
                }
            },
            else => {},
        }
        pc += size;
    }
    return error.TestExpectedEqual;
}

test "syntax error deinit balances empty message allocation" {
    const account = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer account.destroy();
    var atoms = core.atom.AtomTable.init(account);

    var syntax_error = try parser.diagnostics.SyntaxError.create(account.nativeAllocator(), &atoms, core.atom.null_atom, .{}, "");
    syntax_error.deinit();
    atoms.deinit();

    try std.testing.expect(!account.hasOutstandingAllocations());
}

test "source positions and syntax errors carry filename line and column" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "let x = (\n1", .{ .mode = .script, .filename = "bad.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error != null);
    try std.testing.expectEqual(parser.CompilePath.syntax_error_guard, parsed.parse_path);
    try std.testing.expectEqual(@as(u32, 2), parsed.syntax_error.?.position.line);
    try std.testing.expect(parsed.syntax_error.?.message.len > 0);
    try std.testing.expectEqualStrings("bad.js", rt.atoms.name(parsed.syntax_error.?.filename).?);
}

test "compile syntax errors report the failing token position" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_]struct {
        source: []const u8,
        line: u32,
        column: u32,
    }{
        .{ .source = "var x = ;", .line = 1, .column = 9 },
        .{ .source = "const a = 1;\nconst b = 2;\nvar x = ;\nconst c = 3;", .line = 3, .column = 9 },
        .{ .source = "const a = 1;\nconst b = 2;\nvar x = ;", .line = 3, .column = 9 },
        .{ .source = "function f() {\n  const y = 1;\n  const x = ;\n}\nf();", .line = 3, .column = 13 },
    };

    for (cases) |case| {
        var parsed = try compileForTest(rt, case.source, .{ .mode = .script, .filename = "token-position.js" });
        defer parsed.deinit();
        const syntax_error = parsed.syntax_error orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(case.line, syntax_error.position.line);
        try std.testing.expectEqual(case.column, syntax_error.position.column);
    }
}

test "expectToken syntax errors name the expected and actual token kinds" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "if (true {\n  print(\"bad\");\n}", .{ .mode = .script, .filename = "expected-token.js" });
    defer parsed.deinit();
    const syntax_error = parsed.syntax_error orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u32, 1), syntax_error.position.line);
    try std.testing.expectEqual(@as(u32, 10), syntax_error.position.column);
    try std.testing.expectEqualStrings("expected ')', got '{'", syntax_error.message);
}

test "parser error long tail names the unexpected source token" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_]struct {
        source: []const u8,
        message: []const u8,
    }{
        .{ .source = "new.target;", .message = "unexpected identifier" },
        .{ .source = "object.#missing;", .message = "unexpected private name" },
        .{ .source = "{ using resource; }", .message = "expected '=', got ';'" },
    };

    for (cases) |case| {
        var parsed = try compileForTest(rt, case.source, .{
            .mode = .script,
            .filename = "long-tail-message.js",
        });
        defer parsed.deinit();
        const syntax_error = parsed.syntax_error orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(case.message, syntax_error.message);
    }
}

test "statement diagnostics identify the offending source token" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const cases = [_]struct { source: []const u8, message: []const u8, column: u32 }{
        .{ .source = "return 1;", .message = "'return' outside of a function", .column = 1 },
        .{ .source = "  throw\n1;", .message = "line terminator after 'throw'", .column = 3 },
        .{ .source = "  throw /*\n*/ error;", .message = "line terminator after 'throw'", .column = 3 },
        .{ .source = "switch (x) { default: break; default: break; }", .message = "duplicate 'default' clause in switch", .column = 30 },
        .{ .source = "enum E { A B }", .message = "expected ',' or '}' after enum member, got identifier", .column = 12 },
    };
    for (cases) |case| {
        var parsed = try compileForTest(rt, case.source, .{ .mode = .script, .filename = "statement.ts" });
        defer parsed.deinit();
        const diagnostic = parsed.syntax_error orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(case.message, diagnostic.message);
        try std.testing.expectEqual(@as(u32, 1), diagnostic.position.line);
        try std.testing.expectEqual(case.column, diagnostic.position.column);
    }
}

test "parser error long tail names binding pattern and module tokens" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_]struct {
        source: []const u8,
        mode: parser.Mode,
        message: []const u8,
    }{
        .{ .source = "let 5;", .mode = .script, .message = "expected binding name, got number" },
        .{ .source = "let [...rest, tail] = [];", .mode = .script, .message = "expected ']', got ','" },
        .{ .source = "import { value as 5 } from 'dep';", .mode = .module, .message = "expected binding name, got number" },
        .{ .source = "export { value as ; };", .mode = .module, .message = "expected export name, got ';'" },
    };

    for (cases) |case| {
        var parsed = try compileForTest(rt, case.source, .{
            .mode = case.mode,
            .filename = "long-tail-batch-2.js",
        });
        defer parsed.deinit();
        const syntax_error = parsed.syntax_error orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(case.message, syntax_error.message);
    }
}

test "parser error long tail closes semantic and lookahead diagnostics" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_]struct {
        source: []const u8,
        mode: parser.Mode,
        message: []const u8,
        column: u32,
    }{
        .{ .source = "1 2;", .mode = .script, .message = "expected ';', got number", .column = 3 },
        .{ .source = "let value; let value;", .mode = .script, .message = "redeclaration of 'value'", .column = 21 },
        .{ .source = "new import('dep');", .mode = .script, .message = "expected '.', got '('", .column = 11 },
        .{ .source = "let [value} = [];", .mode = .script, .message = "expected ']', got '}'", .column = 11 },
        .{ .source = "let [a, {b] = [];", .mode = .script, .message = "expected '}', got ']'", .column = 11 },
        .{ .source = "class A{*[m]}", .mode = .script, .message = "expected '(', got '}'", .column = 13 },
        .{ .source = "class A{async [m]: number}", .mode = .script, .message = "expected '(', got ':'", .column = 18 },
        .{ .source = "#\\", .mode = .script, .message = "invalid Unicode escape sequence", .column = 1 },
        .{ .source = "x.#\\", .mode = .script, .message = "invalid Unicode escape sequence", .column = 3 },
        .{ .source = "class C { #x; method() { delete this.#x; } }", .mode = .script, .message = "private fields cannot be deleted", .column = 26 },
        .{ .source = "export { missing };", .mode = .module, .message = "export 'missing' is not defined", .column = 20 },
    };

    for (cases) |case| {
        var parsed = try compileForTest(rt, case.source, .{
            .mode = case.mode,
            .filename = "long-tail-batch-3.js",
        });
        defer parsed.deinit();
        const syntax_error = parsed.syntax_error orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(case.message, syntax_error.message);
        try std.testing.expectEqual(case.column, syntax_error.position.column);
    }
}

test "parser source-reachable invariant masks carry specific diagnostics" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_]struct {
        source: []const u8,
        mode: parser.Mode,
        message: []const u8,
    }{
        .{
            .source = "using resource = null;",
            .mode = .script,
            .message = "using declaration is not allowed at the top level of a script",
        },
        .{
            .source = "break missing;",
            .mode = .script,
            .message = "undefined label 'missing'",
        },
        .{
            .source = "label: { continue label; }",
            .mode = .script,
            .message = "continue must target a loop label",
        },
        .{
            .source = "const [...[value] = []] = [];",
            .mode = .script,
            .message = "rest element may not have an initializer",
        },
        .{
            .source = "class Duplicate {} class Duplicate {}",
            .mode = .module,
            .message = "redeclaration of 'Duplicate'",
        },
    };

    for (cases) |case| {
        var parsed = try compileForTest(rt, case.source, .{
            .mode = case.mode,
            .filename = "source-reachable-diagnostic.js",
        });
        defer parsed.deinit();
        const syntax_error = parsed.syntax_error orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(case.message, syntax_error.message);
    }
}

test "lexer syntax errors retain the failing token position" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "const a = 1;\nconst s = \"unterminated", .{ .mode = .script, .filename = "lexer-position.js" });
    defer parsed.deinit();
    const syntax_error = parsed.syntax_error orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u32, 2), syntax_error.position.line);
    try std.testing.expectEqual(@as(u32, 11), syntax_error.position.column);
    try std.testing.expectEqualStrings("unterminated string literal", syntax_error.message);
}

test "direct eval propagates script or module identity without changing display filename" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const referrer = try rt.internAtom("/fixture/scripts/main.mjs");
    var owns_referrer = true;

    var parsed = try compileForTest(
        rt,
        "function outer(){ return function inner(){}; } outer;",
        .{
            .mode = .eval_direct,
            .filename = "<eval>",
            .script_or_module = referrer,
        },
    );
    defer parsed.deinit();

    owns_referrer = false;
    try std.testing.expectEqualStrings("<eval>", rt.atoms.name(parsed.filenameAtom()).?);
    try std.testing.expectEqualStrings("/fixture/scripts/main.mjs", rt.atoms.name(parsed.scriptOrModuleAtom()).?);

    const outer = blk: {
        for (parsed.constants()) |value| {
            if (functionBytecodeFromValue(value)) |fb| break :blk fb;
        }
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqualStrings("<eval>", rt.atoms.name(outer.filenameAtom()).?);
    try std.testing.expectEqualStrings("/fixture/scripts/main.mjs", rt.atoms.name(outer.scriptOrModule()).?);

    const inner = blk: {
        for (outer.cpoolSlice()) |value| {
            if (functionBytecodeFromValue(value)) |fb| break :blk fb;
        }
        return error.TestExpectedEqual;
    };
    try std.testing.expectEqualStrings("<eval>", rt.atoms.name(inner.filenameAtom()).?);
    try std.testing.expectEqualStrings("/fixture/scripts/main.mjs", rt.atoms.name(inner.scriptOrModule()).?);
}

test "script parse mode emits bytecode metadata without AST execution" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "var x = 1; x + 2;", .{ .mode = .script, .filename = "script.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expect(!parsed.isStrict());
    try expectOpcode(parsed.byteCode(), qop.add);
    try std.testing.expectEqual(@as(usize, 0), countOpcode(parsed.byteCode(), qop.drop));
    try std.testing.expect(countOpcode(parsed.byteCode(), qop.return_undef) + countOpcode(parsed.byteCode(), qop.return_async) > 0);
    try std.testing.expectEqual(@as(usize, 0), parsed.constants().len);
}

test "production root modes end in visible return opcodes" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var empty_script = try compileForTest(rt, "", .{ .mode = .script, .filename = "empty.js" });
    defer empty_script.deinit();
    try std.testing.expect(empty_script.syntax_error == null);
    try std.testing.expectEqual(op.return_undef, empty_script.byteCode()[empty_script.byteCode().len - 1]);

    var comment_script = try compileForTest(rt, "/* only a comment */", .{ .mode = .script, .filename = "comment.js" });
    defer comment_script.deinit();
    try std.testing.expect(comment_script.syntax_error == null);
    try std.testing.expectEqual(op.return_undef, comment_script.byteCode()[comment_script.byteCode().len - 1]);

    var completion_script = try compileForTest(rt, "40 + 2", .{
        .mode = .script,
        .filename = "<repl>",
        .return_completion = true,
    });
    defer completion_script.deinit();
    try std.testing.expect(completion_script.syntax_error == null);
    try std.testing.expectEqual(op.@"return", completion_script.byteCode()[completion_script.byteCode().len - 1]);

    var direct_eval = try compileForTest(rt, "1 + 2", .{ .mode = .eval_direct, .filename = "<eval>" });
    defer direct_eval.deinit();
    try std.testing.expect(direct_eval.syntax_error == null);
    try std.testing.expectEqual(op.@"return", direct_eval.byteCode()[direct_eval.byteCode().len - 1]);

    // Indirect eval has a real global `this` binding. Keep a value-producing
    // body here so canonical-root finalization exercises that mode rather than
    // only the empty-program epilogue.
    var indirect_eval = try compileForTest(rt, "this", .{ .mode = .eval_indirect, .filename = "<eval>" });
    defer indirect_eval.deinit();
    try std.testing.expect(indirect_eval.syntax_error == null);
    try std.testing.expectEqual(op.@"return", indirect_eval.byteCode()[indirect_eval.byteCode().len - 1]);

    var module = try compileForTest(rt, "if (false) throw 1;", .{ .mode = .module, .filename = "terminator.mjs" });
    defer module.deinit();
    try std.testing.expect(module.syntax_error == null);
    try std.testing.expectEqual(op.return_undef, module.byteCode()[module.byteCode().len - 1]);
}

test "ordinary script compile publishes one canonical function bytecode root" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "function child() { return 42; } child;", .{
        .mode = .script,
        .filename = "canonical-root.js",
    });
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const root = parsed.functionBytecode() orelse return error.TestExpectedEqual;
    try std.testing.expect(parsed.moduleArtifact() == null);
    try std.testing.expectEqual(op.return_undef, root.byteCode()[root.byteCode().len - 1]);
    try std.testing.expect(root.cpoolSlice().len > 0);
    try std.testing.expect(root.cpoolSlice()[0].is(.function_bytecode));
}

test "canonical root ownership moves out of parser Result exactly once" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "function child() { return 42; } child;", .{
        .mode = .script,
        .filename = "take-canonical-root.js",
    });
    var parsed_alive = true;
    defer if (parsed_alive) parsed.deinit();
    const borrowed = parsed.functionBytecode() orelse return error.TestExpectedEqual;
    const borrowed_header = &borrowed.header;

    const owned = parsed.takeFunctionBytecodeValue() orelse return error.TestExpectedEqual;
    var owned_alive = true;
    try std.testing.expect(owned.is(.function_bytecode));
    try std.testing.expectEqual(borrowed_header, owned.functionBytecodeHeader().?);
    try std.testing.expect(parsed.functionBytecode() == null);

    parsed.deinit();
    parsed_alive = false;
    try std.testing.expectEqual(op.return_undef, borrowed.byteCode()[borrowed.byteCode().len - 1]);
    owned_alive = false;
}

test "canonical module artifact ownership moves out of parser Result exactly once" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "import { value } from './dep.js'; export { value };", .{
        .mode = .module,
        .filename = "take-canonical-module.mjs",
    });
    var parsed_alive = true;
    defer if (parsed_alive) parsed.deinit();
    const borrowed_root = parsed.functionBytecode() orelse return error.TestExpectedEqual;

    var artifact = parsed.takeModuleArtifact() orelse return error.TestExpectedEqual;
    var artifact_alive = true;
    defer if (artifact_alive) artifact.deinit();
    try std.testing.expect(artifact.function_bytecode == borrowed_root);
    try std.testing.expect(artifact.function_bytecode.isModule());
    try std.testing.expectEqual(@as(usize, 1), artifact.record.requests.len);
    try std.testing.expectEqual(@as(usize, 1), artifact.record.imports.len);
    try std.testing.expectEqual(@as(usize, 1), artifact.record.exports.len);
    try std.testing.expect(parsed.functionBytecode() == null);
    try std.testing.expect(parsed.moduleRecord() == null);

    parsed.deinit();
    parsed_alive = false;
    try std.testing.expect(artifact.function_bytecode.isModule());
    artifact.deinit();
    artifact_alive = false;
}

test "implicit arguments always resolves before final global var opcodes" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const realm = try core.RealmContext.create(rt, .{});
    defer realm.destroy();

    const sources = [_][]const u8{
        "function f(a) { return arguments[0]; }",
        "function f(a) { return ({ arguments }).arguments[0]; }",
        "function f(a) { print(arguments[0]); { function arguments() {} } }",
        "function f(a) { { function arguments() {} } return arguments[0]; }",
        "function f(a) { try { throw 1; } catch (arguments) {} return arguments[0]; }",
        "function f(a) { try { throw 1; } catch (arguments) { return arguments; } }",
        "function f(a) { return (() => arguments[0])(); }",
        "function f(a) { arguments = [9]; return arguments[0]; }",
        "function f(a) { { function arguments() {} } arguments = [8]; return arguments[0]; }",
        "function f(a) { return (() => { arguments = [7]; return arguments[0]; })(); }",
        "function f(arguments) { arguments = 6; return arguments; }",
        "function f(a = arguments[0]) { return a; }",
    };

    for (sources, 0..) |source, case_index| {
        var parsed = try parser.compile(
            .{ .realm = realm },
            source,
            .{ .mode = .script, .filename = "arguments-final-bytecode.js" },
        );
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
        const root = parsed.functionBytecode() orelse return error.TestExpectedEqual;
        expectNoGlobalArgumentsVarOpcode(root) catch |err| {
            std.debug.print("arguments final-bytecode case {d} failed\n", .{case_index});
            return err;
        };
    }

    const eval_seed = [_]parser.EvalClosureSeed{.{
        .var_name = core.atom.ids.arguments,
        .closure_type = .ref,
        .var_idx = 0,
    }};
    var direct_eval = try parser.compile(
        .{ .realm = realm },
        "arguments[0]",
        .{
            .mode = .eval_direct,
            .filename = "<eval>",
            .return_completion = true,
            .eval_arguments_allowed = true,
            .eval_closure_seed = &eval_seed,
        },
    );
    defer direct_eval.deinit();
    try std.testing.expect(direct_eval.syntax_error == null);
    try expectNoGlobalArgumentsVarOpcode(direct_eval.functionBytecode() orelse return error.TestExpectedEqual);
}

test "canonical root and child independently keep their compile realm alive" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const realm = try core.RealmContext.create(rt, .{});
    var realm_alive = true;
    defer if (realm_alive) realm.destroy();

    var parsed = try parser.compile(
        .{ .realm = realm, .policy = .{} },
        "function child() { return 1; } child;",
        .{ .mode = .script, .filename = "compile-realm-owner.js" },
    );
    var parsed_alive = true;
    defer if (parsed_alive) parsed.deinit();
    const root = parsed.functionBytecode() orelse return error.TestExpectedEqual;
    const child = findFunctionConstantNamed(&parsed, rt, "child") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(realm, root.realmContext());
    try std.testing.expectEqual(realm, child.realmContext());

    // Drop the facade/public owner. The two finalized FBs must each keep their
    // own QuickJS-style JS_DupContext edge until their individual teardown.
    realm.destroy();
    realm_alive = false;
    try std.testing.expectEqual(realm, root.realmContext());
    try std.testing.expectEqual(realm, child.realmContext());

    parsed.deinit();
    parsed_alive = false;
    // The realm outlives its last release for as long as the two
    // FunctionBytecodes holding its JS_DupContext edges are unreclaimed, and
    // reclaiming a FunctionBytecode is the tracer's decision, not the drop's.
    reclaimNow(rt);
    try std.testing.expect(rt.firstContext() == null);
}

test "runtime strict compile policy is published by root and child finalizers" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const realm = try core.RealmContext.create(rt, .{});
    defer realm.destroy();

    var parsed = try parser.compile(
        .{ .realm = realm, .policy = .{ .runtime_strict = true } },
        "function child(value) { return arguments[0]; } child;",
        .{ .mode = .script, .filename = "runtime-policy.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const root = parsed.functionBytecode() orelse return error.TestExpectedEqual;
    const child = findFunctionConstantNamed(&parsed, rt, "child") orelse return error.TestExpectedEqual;
    try std.testing.expect(root.runtimeStrictMode());
    try std.testing.expect(child.runtimeStrictMode());
    try std.testing.expect(!root.isStrictMode());
    try std.testing.expect(!child.isStrictMode());
    try std.testing.expectEqual(@as(u16, 0), child.openVarRefCount());

    try std.testing.expect(root.runtimeStrictMode());
    try std.testing.expect(!root.isStrictMode());
}

test "module compile publishes one canonical function bytecode plus metadata artifact" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "export const value = 1;", .{
        .mode = .module,
        .filename = "canonical-module-root.mjs",
    });
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
    const artifact = parsed.moduleArtifact() orelse return error.TestExpectedEqual;
    try std.testing.expect(parsed.functionBytecode() == artifact.function_bytecode);
    try std.testing.expect(artifact.function_bytecode.isModule());
    try std.testing.expect(parsed.moduleRecord() == &artifact.record);
}

test "module nested function independently keeps its compile realm alive" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const realm = try core.RealmContext.create(rt, .{});
    var realm_alive = true;
    defer if (realm_alive) realm.destroy();

    var parsed = try parser.compile(
        .{ .realm = realm },
        "export function nested() { return 1; }",
        .{ .mode = .module, .filename = "nested-realm.mjs" },
    );
    var parsed_alive = true;
    defer if (parsed_alive) parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const module = parsed.functionBytecode() orelse return error.TestExpectedEqual;
    const nested = findFunctionConstantNamed(module, rt, "nested") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(realm, nested.realmContext());

    // The canonical module root and every nested FunctionBytecode independently
    // own the compile realm.
    realm.destroy();
    realm_alive = false;
    try std.testing.expectEqual(realm, nested.realmContext());
    parsed.deinit();
    parsed_alive = false;
    // Same edge as the script case: the module root and the nested
    // FunctionBytecode each hold the realm, so the realm's last edge falls
    // only when those two are reclaimed.
    reclaimNow(rt);
    try std.testing.expect(rt.firstContext() == null);
}

test "canonical root and child survive parser arena release allocation churn and GC" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const source =
        \\function child(value) {
        \\  return /a+/.test(value) ? 9007199254740993n : 0n;
        \\}
        \\child;
    ;

    // Warm persistent atom/container capacity so the final equality measures
    // ownership of the compile result, not one-time runtime table growth.
    for (0..2) |_| {
        var warm = try compileForTest(rt, source, .{ .mode = .script, .filename = "canonical-owner.js" });
        try std.testing.expect(warm.syntax_error == null);
        warm.deinit();
    }
    core.execution.retireSpareCompileArena(rt);
    _ = try rt.forceGC(null);
    const live_bytes_before = rt.allocation_diagnostics.allocated_bytes;

    var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "canonical-owner.js" });
    var parsed_owned = true;
    defer if (parsed_owned) parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const root = parsed.functionBytecode() orelse return error.TestExpectedEqual;
    const child = findFunctionConstantNamed(&parsed, rt, "child") orelse return error.TestExpectedEqual;
    try std.testing.expect(!@hasField(engine.bytecode.FunctionBytecode, "cached_view"));

    // Reuse allocations released with the parser arena, then run a collection
    // before reading every published slice again. Arena-backed FB storage would
    // now be overwritten or freed; the Result's owned FB ref keeps root+child
    // alive without materialising a second heap bytecode representation.
    //
    // Tests trace precise-only (no conservative scan), so the Result's
    // native-stack ownership is invisible to the tracer: root the two FB
    // headers explicitly for the survival window. Deactivated before the
    // final release so the freeing assertion still observes the sweep.
    core.execution.retireSpareCompileArena(rt);
    var fb_roots = [_]core.runtime.HeaderRootValue{
        .{ .header = @constCast(&root.header) },
        .{ .header = @constCast(&child.header) },
    };
    var fb_frame = core.runtime.ValueRootFrame{ .headers = &fb_roots };
    var fb_frame_active = true;
    fb_frame.activate(rt);
    defer if (fb_frame_active) fb_frame.deactivate(rt);
    var iteration: usize = 0;
    while (iteration < 32) : (iteration += 1) {
        const size = 4096 + iteration * 257;
        const churn = try rt.nativeAllocator().alloc(u8, size);
        @memset(churn, @intCast(iteration));
        rt.nativeAllocator().free(churn);
    }
    _ = try rt.forceGC(null);

    try std.testing.expectEqual(op.return_undef, root.byteCode()[root.byteCode().len - 1]);
    try std.testing.expectEqual(op.@"return", child.byteCode()[child.byteCode().len - 1]);
    try std.testing.expect(child.cpoolSlice().len >= 2);
    try std.testing.expectEqualStrings("child", rt.atoms.name(child.func_name).?);
    try std.testing.expectEqualSlices(u8, root.byteCode(), parsed.byteCode());

    fb_frame.deactivate(rt);
    fb_frame_active = false;
    parsed.deinit();
    parsed_owned = false;
    _ = try rt.forceGC(null);
    try std.testing.expectEqual(live_bytes_before, rt.allocation_diagnostics.allocated_bytes);
}

test "root strictness comes from directives or host options, never source comments" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var commented = try compileForTest(
        rt,
        "/*---\nflags: [onlyStrict]\n---*/\nfunction acceptsEval(eval) { return eval; }",
        .{ .mode = .script, .filename = "commented-metadata.js" },
    );
    defer commented.deinit();
    try std.testing.expect(commented.syntax_error == null);
    try std.testing.expect(!commented.isStrict());

    var directive = try compileForTest(
        rt,
        "\"other directive\"; \"use strict\"; var local = 1;",
        .{ .mode = .eval_direct, .filename = "directive-eval.js" },
    );
    defer directive.deinit();
    try std.testing.expect(directive.syntax_error == null);
    try std.testing.expect(directive.isStrict());
    try std.testing.expect(!directive.isGlobalVar());

    var host_strict = try compileForTest(
        rt,
        "/* ordinary comment */ function rejectsEval(eval) { return eval; }",
        .{ .mode = .script, .filename = "host-strict.js", .strict = true },
    );
    defer host_strict.deinit();
    try std.testing.expect(host_strict.syntax_error != null);
}

test "eval type owns var and lexical declaration carriers like pinned QuickJS" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var indirect_sloppy = try compileForTest(
        rt,
        "var indirectVar; let indirectLet; class IndirectClass {} function indirectFn() {}",
        .{ .mode = .eval_indirect, .filename = "<eval>" },
    );
    defer indirect_sloppy.deinit();
    try std.testing.expect(indirect_sloppy.syntax_error == null);
    try std.testing.expect(indirect_sloppy.isGlobalVar());
    try std.testing.expect(globalDeclarationClosureNamed(&indirect_sloppy, rt, "indirectVar") != null);
    try std.testing.expect(globalDeclarationClosureNamed(&indirect_sloppy, rt, "indirectLet") == null);
    try std.testing.expect(globalDeclarationClosureNamed(&indirect_sloppy, rt, "IndirectClass") == null);
    try std.testing.expectEqual(
        function_def.VarKind.global_function_decl,
        globalDeclarationClosureNamed(&indirect_sloppy, rt, "indirectFn").?.varKind(),
    );
    try std.testing.expect(varDefNamed(&indirect_sloppy, rt, "indirectVar") == null);
    const indirect_let = varDefNamed(&indirect_sloppy, rt, "indirectLet") orelse return error.TestExpectedEqual;
    const indirect_class = varDefNamed(&indirect_sloppy, rt, "IndirectClass") orelse return error.TestExpectedEqual;
    try std.testing.expect(indirect_let.isLexical() and indirect_let.hasScope());
    try std.testing.expect(indirect_class.isLexical() and indirect_class.hasScope());

    var indirect_strict = try compileForTest(
        rt,
        "'use strict'; var strictVar; let strictLet; class StrictClass {} function strictFn() {}",
        .{ .mode = .eval_indirect, .filename = "<eval>" },
    );
    defer indirect_strict.deinit();
    try std.testing.expect(indirect_strict.syntax_error == null);
    try std.testing.expect(!indirect_strict.isGlobalVar());
    try std.testing.expectEqual(@as(usize, 0), globalDeclarationClosureCount(&indirect_strict));
    const strict_var = varDefNamed(&indirect_strict, rt, "strictVar") orelse return error.TestExpectedEqual;
    const strict_let = varDefNamed(&indirect_strict, rt, "strictLet") orelse return error.TestExpectedEqual;
    const strict_class = varDefNamed(&indirect_strict, rt, "StrictClass") orelse return error.TestExpectedEqual;
    const strict_function = varDefNamed(&indirect_strict, rt, "strictFn") orelse return error.TestExpectedEqual;
    try std.testing.expect(!strict_var.isLexical() and !strict_var.hasScope());
    try std.testing.expect(strict_let.isLexical() and strict_let.hasScope());
    try std.testing.expect(strict_class.isLexical() and strict_class.hasScope());
    try std.testing.expect(!strict_function.isLexical() and !strict_function.hasScope());

    // JS_EVAL_TYPE_GLOBAL is different from indirect eval: strictness does
    // not move its program declarations out of the global declaration table.
    var global_strict = try compileForTest(
        rt,
        "'use strict'; var globalVar; let globalLet; class GlobalClass {} function globalFn() {}",
        .{ .mode = .script, .filename = "script.js" },
    );
    defer global_strict.deinit();
    try std.testing.expect(global_strict.syntax_error == null);
    try std.testing.expect(global_strict.isGlobalVar());
    try std.testing.expect(!globalDeclarationClosureNamed(&global_strict, rt, "globalVar").?.isLexical());
    try std.testing.expect(globalDeclarationClosureNamed(&global_strict, rt, "globalLet").?.isLexical());
    try std.testing.expect(globalDeclarationClosureNamed(&global_strict, rt, "GlobalClass").?.isLexical());
    try std.testing.expectEqual(
        function_def.VarKind.global_function_decl,
        globalDeclarationClosureNamed(&global_strict, rt, "globalFn").?.varKind(),
    );
}

test "ordinary block string literal is not a function-body directive" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "function f(){ { 'use strict'; } return this; }",
        .{ .mode = .script, .filename = "ordinary-block-directive.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const f = findFunctionConstantNamed(&parsed, rt, "f") orelse return error.TestExpectedEqual;
    try std.testing.expect(!f.isStrictMode());
}

test "function body declarations preserve QuickJS source VarDef order" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "function f(){ let a = 1; var b = 2; return a + b; }",
        .{ .mode = .script, .filename = "function-body-vardef-order.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const f = findFunctionConstantNamed(&parsed, rt, "f") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 2), f.varDefs().len);
    try std.testing.expectEqualStrings("a", rt.atoms.name(f.varDefs()[0].var_name) orelse "");
    try std.testing.expectEqualStrings("b", rt.atoms.name(f.varDefs()[1].var_name) orelse "");
}

test "body var discovery does not cross arrow or class method boundaries" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "var x; var y; function outer(){ (()=>{ var x; })(); class C { m(){ var y; } } x = 1; y = 1; }",
        .{ .mode = .script, .filename = "nested-function-var-boundary.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const outer = findFunctionConstantNamed(&parsed, rt, "outer") orelse return error.TestExpectedEqual;
    for (outer.varDefs()) |vd| {
        const name = rt.atoms.name(vd.var_name) orelse "";
        try std.testing.expect(!std.mem.eql(u8, name, "x"));
        try std.testing.expect(!std.mem.eql(u8, name, "y"));
    }
}

test "generic for-of accepts complete parenthesized and indexed member targets" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_][]const u8{
        "let a = {}; for ((a).p of []) { break; }",
        "let a = {}; for (a['p'] of []) { break; }",
    };
    for (cases, 0..) |source, index| {
        var parsed = try compileForTest(
            rt,
            source,
            .{ .mode = .script, .filename = if (index == 0) "for-parenthesized-member.js" else "for-indexed-member.js" },
        );
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
    }
}

test "for-of contextual async lookahead follows QuickJS grammar" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var invalid = try compileForTest(
        rt,
        "var async; for (async of [1]) ;",
        .{ .mode = .script, .filename = "for-of-async-invalid.js" },
    );
    defer invalid.deinit();
    try std.testing.expect(invalid.syntax_error != null);

    const valid_cases = [_][]const u8{
        "var async; for ((async) of [1]) ;",
        "var i = 0; for (async of => {}; i < 1; ++i) {}",
        "async function f() { var async; for await (async of [1]) ; }",
        "async function f() { for await ([value = 10] of [[2]]) {} }",
        "async function f() { for await ({ value = 10 } of [{ value: 2 }]) {} }",
    };
    for (valid_cases) |source| {
        var parsed = try compileForTest(
            rt,
            source,
            .{ .mode = .script, .filename = "for-of-async-valid.js" },
        );
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
    }
}

test "generic for-of parses computed target exactly once in source order" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "let a = {}; for ((a[function x(){}]) of [function y(){}]) { break; }",
        .{ .mode = .script, .filename = "for-computed-target-once.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    try std.testing.expectEqual(@as(usize, 1), countFunctionConstantsNamed(&parsed, rt, "x"));
    try std.testing.expectEqual(@as(usize, 1), countFunctionConstantsNamed(&parsed, rt, "y"));
    try std.testing.expectEqual(@as(usize, 2), parsed.constants().len);
}

test "for statement dispatch only scans top-level semicolons" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_][]const u8{
        "for (let i = (function(){ return 0; })(); i < 1; i++) {}",
        "function f(a){var d;for(d in a);}",
        "let value; for (value of [function(){ return 1; }]) { break; }",
        "let value; for (value of [`x${function(){ return ';'; }()}`]) { break; }",
        "let value; for (value of [/;/]) { break; }",
    };
    for (cases, 0..) |source, index| {
        var parsed = try compileForTest(
            rt,
            source,
            .{ .mode = .script, .filename = if (index == 0) "for-c-style.js" else "for-in-of-no-top-level-semi.js" },
        );
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
    }
}

test "for-in-of keeps Annex B call targets and rejects other invalid assignment targets" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var annex_b_call = try compileForTest(
        rt,
        "function f(){}; for (f() of []) {}",
        .{ .mode = .script, .filename = "annex-b-for-lvalue.js" },
    );
    defer annex_b_call.deinit();
    try std.testing.expect(annex_b_call.syntax_error == null);

    const cases = [_][]const u8{
        "let value = {}; for (value?.x in {}) {}",
        "let a, source = {}; for ([a] = 1 in source) {}",
    };
    for (cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "invalid-for-lvalue.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
    }
}

test "script top-level lexical captured before declaration uses QuickJS global op" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt,
        \\function f() { return x + 1; }
        \\let x;
    , .{ .mode = .script, .filename = "global-closure-tdz.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    // The inner function carries `.global_ref`, but QuickJS resolves every
    // global-family access to OP_get_var. That opcode reads the cell first and
    // performs the lexical-uninitialized check before any global-object
    // fallback; OP_get_var_ref_check is reserved for non-global closures.
    try expectFunctionClosureRecursive(rt, &parsed, "x", function_def.ClosureType.global_ref);
    try std.testing.expect(countOpcodeRecursive(&parsed, qop.get_var) >= 1);
    try std.testing.expectEqual(@as(usize, 0), countOpcodeRecursive(&parsed, qop.get_var_ref_check));
}

test "captured reads encode lexical TDZ in the final var-ref opcode" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var plain = try compileForTest(
        rt,
        "function outer() { var captured = 1; return function inner() { return captured; }; }",
        .{ .mode = .script, .filename = "closure-var-read.js" },
    );
    defer plain.deinit();
    try std.testing.expect(plain.syntax_error == null);

    const plain_reads = countOpcodeRecursive(&plain, qop.get_var_ref) +
        countOpcodeRecursive(&plain, qop.get_var_ref0) +
        countOpcodeRecursive(&plain, qop.get_var_ref1) +
        countOpcodeRecursive(&plain, qop.get_var_ref2) +
        countOpcodeRecursive(&plain, qop.get_var_ref3);
    try std.testing.expect(plain_reads >= 1);
    try std.testing.expectEqual(@as(usize, 0), countOpcodeRecursive(&plain, qop.get_var_ref_check));

    var checked = try compileForTest(
        rt,
        "function outer() { let captured = 1; return function inner() { return captured; }; }",
        .{ .mode = .script, .filename = "closure-let-read.js" },
    );
    defer checked.deinit();
    try std.testing.expect(checked.syntax_error == null);
    try std.testing.expect(countOpcodeRecursive(&checked, qop.get_var_ref_check) >= 1);
}

test "named function self-binding writes do not reach var-ref stores" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var sloppy = try compileForTest(
        rt,
        "(function named() { return function inner() { named = 0; named += 1; named++; ++named; }; });",
        .{ .mode = .script, .filename = "function-name-write.js" },
    );
    defer sloppy.deinit();
    try std.testing.expect(sloppy.syntax_error == null);

    try std.testing.expectEqual(@as(usize, 0), countVarRefStoresRecursive(&sloppy));

    var dynamic = try compileForTest(
        rt,
        "(function named(scope) { with (scope) { named += 1; } return function inner(innerScope) { with (innerScope) { named += 1; } }; });",
        .{ .mode = .script, .filename = "function-name-dynamic-write.js" },
    );
    defer dynamic.deinit();
    try std.testing.expect(dynamic.syntax_error == null);
    // qjs get_lvalue snapshots the selected reference with scope_make_ref;
    // resolve_variables lowers the dynamic probe to dyn_env_probe/make_ref,
    // followed by get_ref_value/put_ref_value. Both the defining frame and captured
    // self-binding must use that transport rather than re-resolving a store.
    try std.testing.expect(countDynEnvProbeRecursive(&dynamic, .make_ref) >= 2);
    try std.testing.expect(countOpcodeRecursive(&dynamic, qop.put_ref_value) >= 2);
    try std.testing.expectEqual(@as(usize, 0), countVarRefStoresRecursive(&dynamic));

    var strict = try compileForTest(
        rt,
        "(function named() { 'use strict'; return function inner() { named = 0; }; });",
        .{ .mode = .script, .filename = "strict-function-name-write.js" },
    );
    defer strict.deinit();
    try std.testing.expect(strict.syntax_error == null);
    try std.testing.expect(countOpcodeRecursive(&strict, qop.throw_error) >= 1);
    try std.testing.expectEqual(@as(usize, 0), countVarRefStoresRecursive(&strict));

    var parameter_default = try compileForTest(
        rt,
        "(function named(value = named) { return value; });",
        .{ .mode = .script, .filename = "function-name-parameter-default.js" },
    );
    defer parameter_default.deinit();
    try std.testing.expect(parameter_default.syntax_error == null);
    // The argument environment is not linked to body scope 0. QuickJS still
    // resolves the fallback name through func_var_idx, never as a global.
    try std.testing.expectEqual(@as(usize, 0), countOpcodeRecursive(&parameter_default, qop.get_var));
    const local_reads = countOpcodeRecursive(&parameter_default, qop.get_loc) +
        countOpcodeRecursive(&parameter_default, qop.get_loc0) +
        countOpcodeRecursive(&parameter_default, qop.get_loc1) +
        countOpcodeRecursive(&parameter_default, qop.get_loc2) +
        countOpcodeRecursive(&parameter_default, qop.get_loc3);
    try std.testing.expect(local_reads >= 1);
}

test "final bytecode authorizes plain var-ref stores before execution" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_]struct {
        label: []const u8,
        source: []const u8,
        target_name: []const u8,
        outer_name: ?[]const u8 = null,
        expected_arg_min: usize = 0,
        expected_local_min: usize = 0,
        expected_plain_ref: usize = 0,
        expected_set_ref: usize = 0,
        expected_global: usize = 0,
        expect_throw: bool = false,
    }{
        .{
            .label = "owned-local-arg.js",
            .source = "function writer(arg) { var local = 0; arg = 1; local = 2; return arg + local; }",
            .target_name = "writer",
            .expected_arg_min = 1,
            .expected_local_min = 1,
        },
        .{
            .label = "sloppy-mutable-ref.js",
            .source = "function outer() { var cell = 0; return function writer() { cell = 1; }; }",
            .outer_name = "outer",
            .target_name = "writer",
            .expected_plain_ref = 1,
        },
        .{
            .label = "strict-mutable-ref.js",
            .source = "function outer(arg) { return function writer() { 'use strict'; arg = 1; }; }",
            .outer_name = "outer",
            .target_name = "writer",
            .expected_plain_ref = 1,
        },
        .{
            .label = "value-producing-ref.js",
            .source = "function outer() { var cell = 0; return function writer() { return cell = 1; }; }",
            .outer_name = "outer",
            .target_name = "writer",
            .expected_set_ref = 1,
        },
        .{
            .label = "sloppy-readonly-ref.js",
            .source = "function outer() { const cell = 0; return function writer() { cell = 1; }; }",
            .outer_name = "outer",
            .target_name = "writer",
            .expect_throw = true,
        },
        .{
            .label = "strict-readonly-ref.js",
            .source = "function outer() { const cell = 0; return function writer() { 'use strict'; cell = 1; }; }",
            .outer_name = "outer",
            .target_name = "writer",
            .expect_throw = true,
        },
        .{
            .label = "global-write.js",
            .source = "var globalCell = 0; function writer() { globalCell = 1; }",
            .target_name = "writer",
            .expected_global = 1,
        },
    };

    // The table is the compiler/executor seam: only already-authorized
    // mutable refs reach plain put/set, while owning slots, globals, and
    // rejected read-only refs stay in their distinct final opcode families.
    for (cases) |case| {
        var parsed = try compileForTest(
            rt,
            case.source,
            .{ .mode = .script, .filename = case.label },
        );
        defer parsed.deinit();
        errdefer std.debug.print("store authorization case failed: {s}\n", .{case.label});
        try std.testing.expect(parsed.syntax_error == null);

        const target = if (case.outer_name) |outer_name| target: {
            const outer = findFunctionConstantNamed(&parsed, rt, outer_name) orelse
                return error.TestExpectedEqual;
            break :target findFunctionConstantNamed(outer, rt, case.target_name) orelse
                return error.TestExpectedEqual;
        } else findFunctionConstantNamed(&parsed, rt, case.target_name) orelse
            return error.TestExpectedEqual;
        const code = target.byteCode();

        const arg_writes =
            countOpcode(code, op.put_arg) +
            countOpcode(code, op.put_arg0) +
            countOpcode(code, op.put_arg1) +
            countOpcode(code, op.put_arg2) +
            countOpcode(code, op.put_arg3);
        const local_writes =
            countOpcode(code, op.put_loc) +
            countOpcode(code, op.put_loc8) +
            countOpcode(code, op.put_loc8_get_loc8) +
            countOpcode(code, op.put_loc0) +
            countOpcode(code, op.put_loc1) +
            countOpcode(code, op.put_loc2) +
            countOpcode(code, op.put_loc3);
        if (case.expected_arg_min == 0) {
            try std.testing.expectEqual(@as(usize, 0), arg_writes);
        } else {
            try std.testing.expect(arg_writes >= case.expected_arg_min);
        }
        if (case.expected_local_min == 0) {
            try std.testing.expectEqual(@as(usize, 0), local_writes);
        } else {
            try std.testing.expect(local_writes >= case.expected_local_min);
        }
        try std.testing.expectEqual(case.expected_plain_ref, countPutVarRefStores(code));
        try std.testing.expectEqual(@as(usize, 0), countCheckedPutVarRefStores(code));
        try std.testing.expectEqual(case.expected_set_ref, countSetVarRefStores(code));
        try std.testing.expectEqual(
            case.expected_plain_ref + case.expected_set_ref,
            countVarRefStoresRecursive(target),
        );
        try std.testing.expectEqual(case.expected_global, countOpcode(code, op.put_var));
        if (case.expect_throw) {
            try std.testing.expect(countOpcode(code, op.throw_error) >= 1);
        } else {
            try std.testing.expectEqual(@as(usize, 0), countOpcode(code, op.throw_error));
        }
    }

    // A top-level mutable module cell is initialized with plain put, then
    // protected by the checked form on a subsequent lexical write. Four
    // preceding imports force the plain initializer through generic index 4.
    var module_mutable = try compileForTest(
        rt,
        "import { a, b, c, d } from 'dep'; export let moduleCell = 0; moduleCell = 1;",
        .{ .mode = .module, .filename = "module-mutable-write-authorization.mjs" },
    );
    defer module_mutable.deinit();
    try std.testing.expect(module_mutable.syntax_error == null);
    try std.testing.expect(module_mutable.closureVars().len >= 5);
    try std.testing.expectEqualStrings(
        "moduleCell",
        rt.atoms.name(module_mutable.closureVars()[4].var_name) orelse "",
    );
    try std.testing.expect(module_mutable.closureVars()[4].isLexical());
    try std.testing.expect(!module_mutable.closureVars()[4].isConst());
    try std.testing.expectEqual(@as(usize, 1), countOpcode(module_mutable.byteCode(), op.put_var_ref));
    try std.testing.expectEqual(@as(usize, 1), countCheckedPutVarRefStores(module_mutable.byteCode()));
    try std.testing.expectEqual(@as(usize, 0), countSetVarRefStores(module_mutable.byteCode()));
    try std.testing.expectEqual(@as(usize, 2), countVarRefStoresRecursive(&module_mutable));

    var found_generic_init = false;
    var found_subsequent_check = false;
    var pc: usize = 0;
    while (pc < module_mutable.byteCode().len) {
        const opcode_id = module_mutable.byteCode()[pc];
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        try std.testing.expect(size != 0 and pc + size <= module_mutable.byteCode().len);
        if (opcode_id == op.put_var_ref) {
            try std.testing.expectEqual(@as(u16, 4), readU16AtOpcode(module_mutable.byteCode(), pc));
            found_generic_init = true;
        } else if (opcode_id == op.put_var_ref_check) {
            try std.testing.expectEqual(@as(u16, 4), readU16AtOpcode(module_mutable.byteCode(), pc));
            found_subsequent_check = true;
        }
        pc += size;
    }
    try std.testing.expect(found_generic_init);
    try std.testing.expect(found_subsequent_check);

    // Module imports are read-only and cannot produce either put or set.
    var imported = try compileForTest(
        rt,
        "import { importedName } from 'dep'; importedName = 1;",
        .{ .mode = .module, .filename = "import-write-authorization.mjs" },
    );
    defer imported.deinit();
    try std.testing.expect(imported.syntax_error == null);
    try std.testing.expect(countOpcode(imported.byteCode(), op.throw_error) >= 1);
    try std.testing.expectEqual(@as(usize, 0), countVarRefStoresRecursive(&imported));

    // Direct eval receives the same final authorization from its seeded
    // closure table: mutable ref -> value-preserving store, const ref ->
    // throw_error.
    const mutable_atom = try rt.internAtom("mutableEval");
    const mutable_seed = [_]parser.EvalClosureSeed{.{
        .var_name = mutable_atom,
        .closure_type = .ref,
        .var_idx = 0,
        .is_lexical = false,
        .is_const = false,
        .var_kind = .normal,
    }};
    var mutable_eval = try compileForTest(rt, "mutableEval = 1; 0;", .{
        .mode = .eval_direct,
        .filename = "<eval>",
        .eval_closure_seed = &mutable_seed,
    });
    defer mutable_eval.deinit();
    try std.testing.expect(mutable_eval.syntax_error == null);
    // Direct eval preserves statement completion, so this assignment uses the
    // value-preserving set family. It is authorized, but deliberately remains
    // outside this plain-put execution candidate.
    try std.testing.expectEqual(@as(usize, 0), countPutVarRefStores(mutable_eval.byteCode()));
    try std.testing.expectEqual(@as(usize, 0), countCheckedPutVarRefStores(mutable_eval.byteCode()));
    try std.testing.expectEqual(@as(usize, 1), countSetVarRefStores(mutable_eval.byteCode()));
    try std.testing.expectEqual(@as(usize, 1), countVarRefStoresRecursive(&mutable_eval));

    const fixed_atom = try rt.internAtom("fixedEval");
    const fixed_seed = [_]parser.EvalClosureSeed{.{
        .var_name = fixed_atom,
        .closure_type = .ref,
        .var_idx = 1,
        .is_lexical = true,
        .is_const = true,
        .var_kind = .normal,
    }};
    var fixed_eval = try compileForTest(rt, "fixedEval = 1;", .{
        .mode = .eval_direct,
        .filename = "<eval>",
        .eval_closure_seed = &fixed_seed,
    });
    defer fixed_eval.deinit();
    try std.testing.expect(fixed_eval.syntax_error == null);
    try std.testing.expect(countOpcode(fixed_eval.byteCode(), op.throw_error) >= 1);
    try std.testing.expectEqual(@as(usize, 0), countSetVarRefStores(fixed_eval.byteCode()));
    try std.testing.expectEqual(@as(usize, 0), countVarRefStoresRecursive(&fixed_eval));
}

test "assignment target scan ignores atom operand bytes" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var held_atoms = std.ArrayList(core.Atom).empty;
    defer {
        held_atoms.deinit(std.testing.allocator);
    }

    var index: u32 = 0;
    while (true) : (index += 1) {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "operand_pad_{d}", .{index});
        const atom_id = try rt.internAtom(name);
        try held_atoms.append(std.testing.allocator, atom_id);
        if ((atom_id.raw() & 0xff) == engine.bytecode.opcode.op.is_undefined_or_null - 1) break;
    }

    var parsed = try compileForTest(rt, "var count2 = 2; while (count2 -= 1) { 3; }", .{ .mode = .eval_direct, .filename = "eval" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
}

test "print calls emit global lookup generic call and receiver-preserving property call bytecode" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "print(1 + 2 * 3); console.log(\"ok\");", .{ .mode = .script, .filename = "print.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);

    var get_var_count: usize = 0;
    var get_prop_count: usize = 0;
    var call_count: usize = 0;
    var call_method_count: usize = 0;
    var mul_index: ?usize = null;
    var add_index: ?usize = null;
    var i: usize = 0;
    while (i < parsed.byteCode().len) {
        const op_val = parsed.byteCode()[i];
        if (op_val == engine.bytecode.opcode.op.mul) mul_index = mul_index orelse i;
        if (op_val == engine.bytecode.opcode.op.add) add_index = add_index orelse i;
        if (op_val == engine.bytecode.opcode.op.get_var) get_var_count += 1;
        if (op_val == engine.bytecode.opcode.op.get_field) get_prop_count += 1;
        if (op_val == engine.bytecode.opcode.op.call) call_count += 1;
        if (op_val == engine.bytecode.opcode.op.call_method) call_method_count += 1;
        i += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), get_var_count);
    try std.testing.expectEqual(@as(usize, 0), get_prop_count);
    try std.testing.expect(call_count + countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call1) >= 1);
    try std.testing.expectEqual(@as(usize, 1), call_method_count);
    try std.testing.expect(mul_index != null);
    try std.testing.expect(add_index != null);
    try std.testing.expect(mul_index.? < add_index.?);
    try std.testing.expect(add_index.? < parsed.byteCode().len);
}

test "simple variable assignments emit var bytecode" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "let value = 5; value = value + 7; print(value);", .{ .mode = .script, .filename = "vars.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);

    var get_var_count: usize = 0;
    for (parsed.byteCode()) |op_val| {
        if (op_val == engine.bytecode.opcode.op.get_var) get_var_count += 1;
    }
    try std.testing.expect(get_var_count >= 1);
    try std.testing.expectEqual(@as(usize, 1), globalDeclarationClosureCount(&parsed));
    try std.testing.expect(globalDeclarationClosureNamed(&parsed, rt, "value").?.isLexical());
}

test "quick parser emits compound assignment and update statements" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "let x = 1; x += 2; x++; print(x);", .{ .mode = .script, .filename = "quick-compound-update.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);

    const add_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.add) + countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.add_loc);
    try std.testing.expect(add_count >= 1);
    try std.testing.expectEqual(@as(usize, 1), globalDeclarationClosureCount(&parsed));
    try std.testing.expect(globalDeclarationClosureNamed(&parsed, rt, "x").?.isLexical());
}

test "add_loc finalization accepts only QuickJS RHS producers" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt,
        \\function emptyRhs() {
        \\  var value = "seed";
        \\  side();
        \\  value += "";
        \\  side();
        \\  return value;
        \\}
        \\function atomRhs() {
        \\  var value = "";
        \\  side();
        \\  value += "x";
        \\  side();
        \\  return value;
        \\}
        \\function intRhs() {
        \\  var value = 0;
        \\  side();
        \\  value += 1;
        \\  side();
        \\  return value;
        \\}
        \\function cpoolRhs() {
        \\  var value = 0;
        \\  side();
        \\  value += 1.5;
        \\  side();
        \\  return value;
        \\}
        \\function taggedRhs() {
        \\  var value = "";
        \\  side();
        \\  value += "123";
        \\  side();
        \\  return value;
        \\}
    , .{ .mode = .script, .filename = "add-loc-rhs.js" });
    defer parsed.deinit();

    const empty_rhs = findFunctionConstantNamed(&parsed, rt, "emptyRhs") orelse return error.TestExpectedEqual;
    try expectSemanticOpcodeSequence(empty_rhs.byteCode(), &.{
        op.push_atom_value,
        op.put_loc,
        op.get_var,
        op.call,
        op.drop,
        op.push_atom_value,
        op.add_loc,
        op.get_var,
        op.call,
        op.drop,
        op.get_loc,
        op.@"return",
    });
    try std.testing.expectEqual(@as(usize, 2), countSemanticOpcode(empty_rhs.byteCode(), op.push_atom_value));
    const short_empty_count = countOpcode(empty_rhs.byteCode(), op.push_empty_string);
    try std.testing.expect(short_empty_count <= 1);
    var empty_rhs_atom_count: usize = 0;
    var empty_rhs_empty_atom_count: usize = 0;
    var empty_rhs_atom_it = empty_rhs.atomOperandIterator();
    while (empty_rhs_atom_it.next()) |atom_id| {
        empty_rhs_atom_count += 1;
        empty_rhs_empty_atom_count += @intFromBool(atom_id == core.atom.ids.empty_string);
    }
    try std.testing.expectEqual(2 - short_empty_count, empty_rhs_atom_count);
    try std.testing.expectEqual(1 - short_empty_count, empty_rhs_empty_atom_count);

    const atom_rhs = findFunctionConstantNamed(&parsed, rt, "atomRhs") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), countOpcode(atom_rhs.byteCode(), op.add_loc));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(atom_rhs.byteCode(), op.add));

    const int_rhs = findFunctionConstantNamed(&parsed, rt, "intRhs") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), countOpcode(int_rhs.byteCode(), op.add_loc));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(int_rhs.byteCode(), op.add));

    const cpool_rhs = findFunctionConstantNamed(&parsed, rt, "cpoolRhs") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), countOpcode(cpool_rhs.byteCode(), op.add_loc));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(cpool_rhs.byteCode(), op.add));
    try std.testing.expectEqual(@as(usize, 1), countSemanticOpcode(cpool_rhs.byteCode(), op.push_const));

    const tagged_rhs = findFunctionConstantNamed(&parsed, rt, "taggedRhs") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), countOpcode(tagged_rhs.byteCode(), op.add_loc));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(tagged_rhs.byteCode(), op.add));
    try std.testing.expectEqual(@as(usize, 1), countSemanticOpcode(tagged_rhs.byteCode(), op.push_const));
    try std.testing.expectEqual(@as(usize, 1), tagged_rhs.cpoolSlice().len);
    const tagged_string = tagged_rhs.cpoolSlice()[0].asStringBodyRaw() orelse return error.TestExpectedEqual;
    try std.testing.expect(tagged_string.eqlBytes("123"));
}

test "add_loc finalization attributes a multiline local RHS to the operator" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt,
        \\function addLocal() {
        \\  var value = 0;
        \\  side();
        \\  value +=
        \\    1;
        \\  side();
        \\  return value;
        \\}
    , .{ .mode = .script, .filename = "add-loc-source.js" });
    defer parsed.deinit();

    const child = findFunctionConstantNamed(&parsed, rt, "addLocal") orelse return error.TestExpectedEqual;
    const code = child.byteCode();
    var rhs_pc: ?usize = null;
    var pc: usize = 0;
    while (pc < code.len) {
        const op_id = code[pc];
        const size = engine.bytecode.opcode.sizeOf(op_id);
        if (size == 0 or pc + size > code.len) return error.TestExpectedEqual;
        if (integerPushValueAtOpcode(code, pc) == 1 and pc + size < code.len and
            semanticOpcodeForTest(code[pc + size]) == op.add_loc)
        {
            rhs_pc = pc;
            break;
        }
        pc += size;
    }

    const source_loc = try engine.bytecode.pipeline.pc2line.findSourceLocation(
        child.pc2lineBuf(),
        @intCast(rhs_pc orelse return error.TestExpectedEqual),
    );
    try std.testing.expectEqual(@as(i32, 4), source_loc.line_num);
    try std.testing.expectEqual(@as(i32, 9), source_loc.col_num);
}

test "quick parser emits arithmetic compound assignment operators" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "let x = 10; x -= 3; x *= 2; x /= 7; x %= 2; print(x);", .{ .mode = .script, .filename = "quick-compound-arithmetic.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.sub));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.mul));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.div));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.mod));
}

test "quick parser does not claim update expression values" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "let x = 1; print(x++);", .{ .mode = .script, .filename = "quick-update-expression-fallback.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
}

test "quick parser emits basic array and object literals" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "const arr = [1, 2, 3]; const obj = { a: arr[0], b: 2 }; print(obj.a + obj.b);", .{ .mode = .script, .filename = "quick-literals.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);

    const new_array_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.array_from);
    const new_object_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.object) +
        countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.object_slots4);
    const get_index_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.get_array_el);
    try std.testing.expect(new_array_count >= 1);
    try std.testing.expect(new_object_count >= 1);
    try std.testing.expect(get_index_count >= 1);
}

test "quick parser emits object property assignment" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "const obj = { x: 1 }; obj.x = obj.x + 2; print(obj.x);", .{ .mode = .script, .filename = "quick-property-assignment.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);

    const get_prop_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.get_field);
    const set_prop_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.put_field);
    try std.testing.expect(get_prop_count >= 2);
    try std.testing.expectEqual(@as(usize, 1), set_prop_count);
}

test "quick parser emits optional property access for object and nullish bases" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "const obj = { a: { b: 42 } }; print(obj?.a?.b); print(obj?.x?.y); print(undefined?.a);", .{ .mode = .script, .filename = "quick-optional-property.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);

    const optional_get_prop_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.is_undefined_or_null);
    try std.testing.expectEqual(@as(usize, 5), optional_get_prop_count);
}

test "quick parser preserves parenthesized postfix bases" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "const obj = { x: 1 }; print((obj).x); print(({ y: obj.x + 2 }).y); print(([3, 4])[1]); print(({ n: null })?.n);", .{ .mode = .script, .filename = "quick-parenthesized-postfix.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);

    const get_prop_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.get_field);
    const optional_get_prop_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.is_undefined_or_null);
    const get_index_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.get_array_el);
    try std.testing.expect(get_prop_count >= 3);
    try std.testing.expectEqual(@as(usize, 1), optional_get_prop_count);
    try std.testing.expectEqual(@as(usize, 1), get_index_count);
}

test "quick parser keeps conditional member callee branches at one stack slot" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const source =
        \\var o = { x: function () { return 5; }, y: function () { return 6; } };
        \\var A = null;
        \\var B = true;
        \\(A ?? o.x)();
        \\(A || o.x)();
        \\(B && o.x)();
        \\(B ? A : o.x)();
        \\(A ?? o["y"])();
        \\new (A ?? o.x)();
        \\new (B ? A : o.x)();
    ;
    var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "conditional-member-callee.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expectEqual(@as(usize, 0), countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_method));
    try std.testing.expect(countCalls(parsed.byteCode()) >= 5);
    try std.testing.expect(countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_constructor) >= 2);
}

test "quick parser retrofits forward var captures into nested closures" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const source =
        \\function outer(){
        \\  var get = (function(){ return function(){ return CW; }; })();
        \\  var CW = 42;
        \\}
        \\function wrapper(){
        \\  var getTarget = function(){ return Target; };
        \\  var Target = function Target(){};
        \\  return getTarget;
        \\}
    ;
    // Debug parser frames are substantially larger than ReleaseFast frames;
    // use the same test-runtime stack budget as TestEngine.
    rt.setNativeStackSize(core.runtime.default_native_stack_size * 4);
    var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "forward-var-capture.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try expectFunctionClosureRecursive(rt, &parsed, "CW", .local);
    try expectFunctionClosureRecursive(rt, &parsed, "CW", .ref);
    try expectFunctionClosureRecursive(rt, &parsed, "Target", .local);
}

test "quick parser still promotes unconditional parenthesized member calls" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "var o = { x: function () {} }; (o.x)(); ((o.x))(); ((A ?? o).x)();", .{ .mode = .script, .filename = "parenthesized-member-call.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expectEqual(@as(usize, 3), countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_method));
}

test "call consumers use final-op provenance for eval with super and comma tags" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var eval_calls = try compileForTest(
        rt,
        \\function probe() {
        \\  const local = 1;
        \\  const holder = { get() { return eval; } };
        \\  holder.get()("typeof local");
        \\  (eval)("local");
        \\  (0, eval)("typeof local");
        \\  eval?.("typeof local");
        \\}
    ,
        .{ .mode = .script, .filename = "call-consumer-eval.js" },
    );
    defer eval_calls.deinit();
    try std.testing.expect(eval_calls.syntax_error == null);
    try std.testing.expectEqual(@as(usize, 1), countOpcodeRecursive(&eval_calls, qop.eval));

    var with_calls = try compileForTest(
        rt,
        \\var scope = { method() {}, tag() {} };
        \\with (scope) { (method)(); tag``; }
    ,
        .{ .mode = .script, .filename = "call-consumer-with.js" },
    );
    defer with_calls.deinit();
    try std.testing.expect(with_calls.syntax_error == null);
    try std.testing.expectEqual(@as(usize, 2), countOpcodeRecursive(&with_calls, qop.call_method));

    var super_calls = try compileForTest(
        rt,
        \\class Base { method() {} tag() {} }
        \\class Derived extends Base {
        \\  probe() { return [(super.method)(), (super.tag)``]; }
        \\}
    ,
        .{ .mode = .script, .filename = "call-consumer-super.js" },
    );
    defer super_calls.deinit();
    try std.testing.expect(super_calls.syntax_error == null);
    try std.testing.expect(countOpcodeRecursive(&super_calls, qop.call_method) >= 2);

    var comma_tag = try compileForTest(
        rt,
        \\var receiver = { tag() {} };
        \\(0, receiver.tag)``;
    ,
        .{ .mode = .script, .filename = "call-consumer-comma-tag.js" },
    );
    defer comma_tag.deinit();
    try std.testing.expect(comma_tag.syntax_error == null);
    try std.testing.expectEqual(@as(usize, 0), countOpcodeRecursive(&comma_tag, qop.call_method));
    try std.testing.expectEqual(@as(usize, 1), countSemanticOpcodeRecursive(&comma_tag, qop.call));
}

test "quick parser lowers JSON stringify and parse to transitional JSON bytecode" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "const text = JSON.stringify({ a: 1 }); print(JSON.parse(text).a);", .{ .mode = .script, .filename = "quick-json-domain.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expect(countCalls(parsed.byteCode()) >= 1);
}

test "quick parser lowers Math calls to transitional Math bytecode" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "print(Math.abs(-5)); print(Math.pow(2, 3)); print(Math.min(1, 2, 3));", .{ .mode = .script, .filename = "quick-math-domain.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expect(countCalls(parsed.byteCode()) >= 3);
}

test "quick parser lowers URI calls to transitional URI bytecode" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "console.log(encodeURI(\"a b?x=1&y=2#z\")); print(decodeURIComponent(\"a%20b%3Fx%3D1\"));", .{ .mode = .script, .filename = "quick-uri-domain.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expect(countCalls(parsed.byteCode()) >= 2);
}

test "quick parser lowers Number parse helpers to transitional number bytecode" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "print(parseInt(\"0x10\")); print(parseInt(\"0x10\", 10)); print(parseFloat(\"1.5x\")); print(Number.parseInt(\"42\")); print(Number.parseFloat(\"3.14\")); print(Number.NaN); print(Number.POSITIVE_INFINITY); print(Number.NEGATIVE_INFINITY);",
        .{ .mode = .script, .filename = "quick-number-parse-domain.js" },
    );
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expect(countCalls(parsed.byteCode()) >= 5);
}

test "quick parser lowers supported Date helpers to receiver-preserving property calls" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "print(Date()); print(Date.UTC(2024, 0, 1)); print(Date.parse(\"2024-01-01T00:00:00Z\")); print(Date.now()); const d = new Date(0); print(d.getTime()); print(d.toISOString());",
        .{ .mode = .script, .filename = "quick-date-domain.js" },
    );
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expect(countCalls(parsed.byteCode()) >= 4);
    try std.testing.expect(countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_constructor) >= 1);
    try std.testing.expect(countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_method) >= 2);
}

test "quick parser lowers supported RegExp helpers to receiver-preserving property calls" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "const r = new RegExp(\"a\", \"g\"); print(r.toString()); print(r.test(\"a\")); print(r.exec(\"a\"));",
        .{ .mode = .script, .filename = "quick-regexp-domain.js" },
    );
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expect(countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_constructor) >= 1);
    try std.testing.expect(countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_method) >= 3);
}

test "RegExp property calls keep QuickJS call_method bytecode" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var cached = try compileForTest(
        rt,
        "const r = /a+b/; r.test(\"aaab\");",
        .{ .mode = .script, .filename = "regexp-cached-prepared.js" },
    );
    defer cached.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, cached.parse_path);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(cached.byteCode(), engine.bytecode.opcode.op.get_field2));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(cached.byteCode(), engine.bytecode.opcode.op.call_method));

    var literal = try compileForTest(
        rt,
        "/a+b/.test(\"aaab\");",
        .{ .mode = .script, .filename = "regexp-literal-fuse.js" },
    );
    defer literal.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, literal.parse_path);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(literal.byteCode(), engine.bytecode.opcode.op.get_field2));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(literal.byteCode(), engine.bytecode.opcode.op.call_method));
}

test "function predeclare scan skips slash-equals regexp literals" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\function RegExpBenchmark() {
        \\  var re0 = /^ba/;
        \\  var re1 = /(((\w+):\/\/)([^\/:]*)(:(\d+))?)?([^#?]*)(\?([^#]*))?(#(.*))?/;
        \\  var re8 = /=/;
        \\  return re0.test("ba") && re1.test("http://example") && re8.test("=");
        \\}
        \\RegExpBenchmark();
    ,
        .{ .mode = .script, .filename = "regexp-slash-equals-predeclare.js" },
    );
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expect(parsed.syntax_error == null);
}

test "slash after do starts a regexp while prescaning a class body" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\class C {
        \\  m() {
        \\    do /{/g; while (0)
        \\    return this.#x;
        \\  }
        \\  #x = 1;
        \\}
    ,
        .{ .mode = .script, .filename = "slash-after-do.js" },
    );
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
}

test "slash after else starts a regexp while prescaning a class body" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\class C {
        \\  m() {
        \\    if (0) {} else /{/g
        \\    return this.#x;
        \\  }
        \\  #x = 1;
        \\}
    ,
        .{ .mode = .script, .filename = "slash-after-else.js" },
    );
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
}

test "slash after of divides as an identifier and starts a regexp contextually" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var divided = try compileForTest(
        rt,
        "var of = 4, g = 2; of / g / 1;",
        .{ .mode = .script, .filename = "slash-after-of-ident.js" },
    );
    defer divided.deinit();
    try std.testing.expect(divided.syntax_error == null);
    try std.testing.expectEqual(@as(usize, 2), countOpcode(divided.byteCode(), engine.bytecode.opcode.op.div));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(divided.byteCode(), engine.bytecode.opcode.op.regexp));

    var contextual = try compileForTest(
        rt,
        "for (const x of /a/g[Symbol.split](\"bab\")) {}",
        .{ .mode = .script, .filename = "slash-after-of-keyword.js" },
    );
    defer contextual.deinit();
    try std.testing.expect(contextual.syntax_error == null);
    try std.testing.expect(countOpcodeRecursive(&contextual, engine.bytecode.opcode.op.regexp) >= 1);

    var semicolon_inside = try compileForTest(
        rt,
        "for (const x of /a;b/) {}",
        .{ .mode = .script, .filename = "slash-after-of-semicolon.js" },
    );
    defer semicolon_inside.deinit();
    try std.testing.expect(semicolon_inside.syntax_error == null);

    var cstyle = try compileForTest(
        rt,
        "var of = 0; for (of / 2; of < 1; of++) {}",
        .{ .mode = .script, .filename = "slash-after-of-cstyle.js" },
    );
    defer cstyle.deinit();
    try std.testing.expect(cstyle.syntax_error == null);
    try std.testing.expect(countOpcode(cstyle.byteCode(), engine.bytecode.opcode.op.div) >= 1);

    const heads = [_][]const u8{
        "for (const of of /a;b/) {}",
        "for (let of of /a;b/) {}",
        "for (var of of /a;b/) {}",
        "for (of of /a;b/) {}",
        "for (yield of /a;b/) {}",
        "for (await of /a;b/) {}",
        "for (package of /a;b/) {}",
        "for ((of) of /a;b/) {}",
        "for (x.of of /a;b/) {}",
    };
    for (heads) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "slash-after-of-head.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
    }
}

test "for-of regexp in a class method survives prescan" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\class C {
        \\  m() {
        \\    for (const x of /{/) {}
        \\    return this.#x;
        \\  }
        \\  #x = 1;
        \\}
    ,
        .{ .mode = .script, .filename = "for-of-regexp-class.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);

    var divided = try compileForTest(
        rt,
        \\class C {
        \\  m() {
        \\    var of = 4, g = 2;
        \\    return of / g;
        \\  }
        \\  #x = 1;
        \\}
    ,
        .{ .mode = .script, .filename = "for-of-div-class.js" },
    );
    defer divided.deinit();
    try std.testing.expect(divided.syntax_error == null);
    try std.testing.expect(countOpcodeRecursive(&divided, engine.bytecode.opcode.op.div) >= 1);
    try std.testing.expectEqual(@as(usize, 0), countOpcodeRecursive(&divided, engine.bytecode.opcode.op.regexp));

    var cstyle = try compileForTest(
        rt,
        \\class C {
        \\  m() {
        \\    var of = 0;
        \\    for (of / 2; of < 1; of++) {}
        \\    return this.#x;
        \\  }
        \\  #x = 1;
        \\}
    ,
        .{ .mode = .script, .filename = "for-of-cstyle-class.js" },
    );
    defer cstyle.deinit();
    try std.testing.expect(cstyle.syntax_error == null);
    try std.testing.expect(countOpcodeRecursive(&cstyle, engine.bytecode.opcode.op.div) >= 1);
}

test "for-of regexp in a namespace body survives prescan" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\namespace N {
        \\  export function f() {
        \\    for (const x of /{/) {}
        \\  }
        \\  export var exported = 1;
        \\}
    ,
        .{ .mode = .script, .filename = "for-of-regexp-namespace.ts" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);

    var divided = try compileForTest(
        rt,
        \\namespace N {
        \\  export function f() {
        \\    var of = 4, g = 2;
        \\    return of / g;
        \\  }
        \\}
    ,
        .{ .mode = .script, .filename = "for-of-div-namespace.ts" },
    );
    defer divided.deinit();
    try std.testing.expect(divided.syntax_error == null);
    try std.testing.expect(countOpcodeRecursive(&divided, engine.bytecode.opcode.op.div) >= 1);
    try std.testing.expectEqual(@as(usize, 0), countOpcodeRecursive(&divided, engine.bytecode.opcode.op.regexp));

    var cstyle = try compileForTest(
        rt,
        \\namespace N {
        \\  export function f() {
        \\    var of = 0;
        \\    for (of / 2; of < 1; of++) {}
        \\  }
        \\}
    ,
        .{ .mode = .script, .filename = "for-of-cstyle-namespace.ts" },
    );
    defer cstyle.deinit();
    try std.testing.expect(cstyle.syntax_error == null);
    try std.testing.expect(countOpcodeRecursive(&cstyle, engine.bytecode.opcode.op.div) >= 1);
}

test "for-of regexp inside a skipped function still sees a later direct eval" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\function outer() {
        \\  unresolved = function () {
        \\    for (const y of /{/) {}
        \\  } + eval("1");
        \\}
    ,
        .{ .mode = .script, .filename = "for-of-regexp-function-scan.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expect(countOpcodeRecursive(&parsed, op.eval) >= 1);
    try std.testing.expect(countDynEnvProbeRecursive(&parsed, .make_ref) >= 1);
}

test "quick parser lowers supported Promise helpers to receiver-preserving property calls" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\const p = new Promise((resolve, reject) => {
        \\    resolve(1);
        \\});
        \\print(typeof p);
        \\print(Promise.resolve(1));
        \\print(Promise.all([1, 2]));
        \\print(Promise.race([Promise.resolve(3), 4]));
        \\print(Promise.reject(1));
    ,
        .{ .mode = .script, .filename = "quick-promise-domain.js" },
    );
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expect(countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_constructor) >= 1);
    try std.testing.expect(countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_method) >= 4);
}

test "quick parser lowers supported collection helpers to receiver-preserving property calls" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\const map = new Map();
        \\map.set("key", 1);
        \\print(map.get("key"));
        \\print(map.has("key"));
        \\print(map.delete("key"));
        \\map.clear();
        \\const set = new Set();
        \\set.add(1);
        \\print(set.has(1));
        \\print(set.delete(1));
        \\set.clear();
        \\const weakMap = new WeakMap();
        \\const key = {};
        \\weakMap.set(key, 2);
        \\print(weakMap.get(key));
        \\print(weakMap.has(key));
        \\print(weakMap.delete(key));
        \\const weakSet = new WeakSet();
        \\const weakKey = {};
        \\weakSet.add(weakKey);
        \\print(weakSet.has(weakKey));
        \\print(weakSet.delete(weakKey));
    ,
        .{ .mode = .script, .filename = "quick-collection-domain.js" },
    );
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expect(countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_constructor) >= 4);
    try std.testing.expect(countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_method) >= 16);
}

test "template interpolation emits string concatenation" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "const x = 10; const y = 20; print(`${x} + ${y} = ${x + y}`);", .{ .mode = .script, .filename = "template.js" });
    defer parsed.deinit();

    var add_count: usize = 0;
    for (parsed.byteCode()) |op_val| {
        if (op_val == engine.bytecode.opcode.op.add) add_count += 1;
    }
    try std.testing.expect(add_count >= 1);
}

test "simple arrays emit receiver-preserving property calls" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "const arr = [1, 2, 3]; print(arr); print(arr.length); print(arr[0]); print(arr.map(x => x * 2));", .{ .mode = .script, .filename = "array.js" });
    defer parsed.deinit();

    const new_array_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.array_from);
    const get_index_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.get_array_el);
    const map_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.get_field) +
        countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.get_field2);
    const call_prop_count = countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_method);
    try std.testing.expectEqual(@as(usize, 1), new_array_count);
    try std.testing.expectEqual(@as(usize, 1), get_index_count);
    try std.testing.expect(map_count >= 1 or call_prop_count >= 1);
    try std.testing.expectEqual(@as(usize, 1), call_prop_count);
}

test "simple functions and arrows emit inline helper bytecode" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "function add(a, b) { return a + b; } print(add(2, 3)); const double = x => x * 2; print(double(21)); function fact(n) { return n <= 1 ? 1 : n * fact(n - 1); } print(fact(6));", .{ .mode = .script, .filename = "functions.js" });
    defer parsed.deinit();

    var add_count: usize = 0;
    var mul_count: usize = 0;
    var factorial_count: usize = 0;
    for (parsed.byteCode()) |op_val| {
        if (op_val == engine.bytecode.opcode.op.add) add_count += 1;
        if (op_val == engine.bytecode.opcode.op.mul) mul_count += 1;
        if (op_val == engine.bytecode.opcode.op.call) factorial_count += 1;
    }
    add_count += countOpcodeRecursive(&parsed, engine.bytecode.opcode.op.add);
    mul_count += countOpcodeRecursive(&parsed, engine.bytecode.opcode.op.mul);
    factorial_count += countOpcodeRecursive(&parsed, engine.bytecode.opcode.op.call);
    try std.testing.expect(add_count >= 1);
    try std.testing.expect(mul_count >= 1);
    try std.testing.expect(factorial_count >= 1 or countOpcodeRecursive(&parsed, engine.bytecode.opcode.op.call1) >= 1);
}

test "unsupported spread call reports syntax guard" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "print(...[1]);", .{ .mode = .script, .filename = "fallback.js" });
    defer parsed.deinit();

    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
}

test "test262 frontmatter does not affect quick parser behavior" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const source =
        "/*---\n" ++
        "negative:\n" ++
        "  phase: runtime\n" ++
        "  type: Test262Error\n" ++
        "---*/\n" ++
        "assert.sameValue(1 + 1, 2);";
    var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "metadata.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.get_var));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.get_field));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.get_field2));
    try std.testing.expectEqual(@as(usize, 0), countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(parsed.byteCode(), engine.bytecode.opcode.op.call_method));
}

test "test262 prelude frontmatter parses nested private methods after line_num temp" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const source =
        \\function prelude() {}
        \\if (typeof $262 === "object" && typeof $262.evalScript !== "function") {
        \\  $262.evalScript = function(source) { return (0, eval)(source); };
        \\}
        \\/*---
        \\description: Value when private name describes a method
        \\info: |
        \\  7. Let privateName be ? GetValue(privateNameBinding).
        \\  8. Assert: privateName is a Private Name.
        \\  [...]
        \\features: [class-methods-private, class-fields-private-in]
        \\---*/
        \\let Child;
        \\let parentCount = 0;
        \\let childCount = 0;
        \\class Parent {
        \\  #parent() {
        \\    parentCount += 1;
        \\  }
        \\  static init() {
        \\    Child = class {
        \\      #child() {
        \\        childCount += 1;
        \\      }
        \\      static isNameIn(value) {
        \\        return #child in value;
        \\      }
        \\    };
        \\  }
        \\}
    ;
    var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "metadata-private-methods.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expectEqual(@as(usize, 0), countOpcodeRecursive(&parsed, qop.line_num));
    try std.testing.expect(countOpcodeRecursive(&parsed, qop.private_in) >= 1);
}

test "arrow early errors reject non-simple strict and invalid rest parameters" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_][]const u8{
        "0, ([element]) => { \"use strict\"; };",
        "0, (x = 0, x) => {};",
        "0, (...x = []) => {};",
        "var f; f = ([...{ x } = []]) => {};",
        "var f; f = ([...x, y]) => {};",
        "var x = ({ def\\u{61}ult }) => {};",
    };

    for (cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "arrow-early-error.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
        try std.testing.expect(parsed.syntax_error.?.message.len > 0);
    }
}

test "strict parameter binding names follow directive and method grammar" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const rejected = [_][]const u8{
        "(arguments) => { 'use strict'; };",
        "(eval) => { 'use strict'; };",
        "arguments => { 'use strict'; };",
        "eval => { 'use strict'; };",
        "async (arguments) => { 'use strict'; };",
        "async eval => { 'use strict'; };",
        "function f(arguments) { 'use strict'; }",
        "function f(eval) { 'use strict'; }",
        "({ m(arguments) { 'use strict'; } });",
        "({ m(eval) { 'use strict'; } });",
        "({ set x(arguments) { 'use strict'; } });",
        "({ set x(eval) { 'use strict'; } });",
        "class C { m(arguments) {} }",
        "class C { m(eval) {} }",
        "class C { set x(arguments) {} }",
        "(a = 1) => { 'use strict'; };",
        "function f(a = 1) { 'use strict'; }",
    };
    for (rejected) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "strict-parameter-matrix.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
    }

    const accepted = [_][]const u8{
        "({ get arguments() { 'use strict'; } });",
        "({ get eval() { 'use strict'; } });",
        "class C { get arguments() {} }",
        "(arguments) => {};",
        "(eval) => {};",
        "function f(arguments) {}",
        "({ m(arguments) {} });",
    };
    for (accepted) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "strict-parameter-matrix.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
    }
}

test "retroactive strict arrow parameter errors retain the binding position" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_][]const u8{
        \\const fn = (
        \\  arguments
        \\) => {
        \\  'use strict';
        \\};
        ,
        \\const fn = (
        \\  eval
        \\) => {
        \\  'use strict';
        \\};
        ,
    };
    for (cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "strict-arrow-position.js" });
        defer parsed.deinit();
        const syntax_error = parsed.syntax_error orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(u32, 2), syntax_error.position.line);
        try std.testing.expectEqual(@as(u32, 3), syntax_error.position.column);
    }
}

test "arrow early error checks do not reject valid nested rest destructuring" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "var f; f = ([...[...x]]) => {};", .{ .mode = .script, .filename = "arrow-valid-rest.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expect(countFunctionClosures(parsed.byteCode()) > 0);
    const arrow = try expectFunctionConstant(&parsed, 0);
    try std.testing.expectEqual(function_def.FunctionKind.normal, arrow.functionKind());
    try std.testing.expect(!arrow.hasPrototype());
    try expectOpcode(arrow.byteCode(), qop.for_of_start);
    try expectOpcode(arrow.byteCode(), qop.return_undef);
}

test "destructuring rest parameter defaults enforce await and yield early errors" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_][]const u8{
        "async function f(...[value = await 1]) {}",
        "var f = async (...{ 0: value = await 1 }) => {};",
        "function* g(...[value = yield 1]) {}",
        "var g = function* (...{ 0: value = yield 1 }) {};",
    };

    for (cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "rest-parameter-default-early-error.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
        try std.testing.expect(parsed.syntax_error.?.message.len > 0);
    }
}

test "assignment destructuring early errors reject invalid rest forms" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_][]const u8{
        "0, [...x, y] = [];",
        "0, [...x = 1] = [];",
        "0, [...[(x, y)]] = [[]];",
        "0, [...{ get x() {} }] = [[]];",
        "0, {...rest, b} = {};",
        "0, [[(x, y)]] = [[]];",
        "0, [{ get x() {} }] = [{}];",
        "0, { x: [(x, y)] } = { x: [] };",
        "0, { x: { get x() {} } } = { x: {} };",
        "/*---\nfeatures: [optional-chaining, destructuring-binding]\nnegative:\n  phase: parse\n  type: SyntaxError\n---*/\n0, [x?.y = 42] = [23];",
        "0, { default } = {};",
        "0, { bre\\u0061k } = {};",
        "0, { def\\u{61}ult } = {};",
        "(function*() { 0, { yield } = {}; });",
    };

    for (cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "assignment-early-error.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
        try std.testing.expect(parsed.syntax_error.?.message.len > 0);
    }

    // The test262 runner, not the JavaScript parser, interprets onlyStrict
    // metadata. Pass the resulting host option explicitly while retaining the
    // original source comment as an inert comment.
    const only_strict_cases = [_][]const u8{
        "/*---\nflags: [generated, onlyStrict]\n---*/\n0, { eval } = {};",
        "/*---\nflags: [generated, onlyStrict]\n---*/\n0, [arguments] = [];",
        "/*---\nflags: [generated, onlyStrict]\n---*/\n(eval) = 20;",
        "/*---\nflags: [generated, onlyStrict]\n---*/\n(arguments) = 20;",
        "/*---\nflags: [generated, onlyStrict]\n---*/\n0, [ x = yield ] = [];",
        "/*---\nflags: [generated, onlyStrict]\n---*/\n0, { x: x[yield] } = {};",
    };
    for (only_strict_cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "assignment-early-error.js", .strict = true });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
        try std.testing.expect(parsed.syntax_error.?.message.len > 0);
    }
}

test "assignment destructuring early errors allow reserved property names" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_]struct {
        source: []const u8,
        property: []const u8,
    }{
        .{ .source = "var y = { default: x } = { default: 42 };", .property = "default" },
        .{ .source = "var y = { bre\\u0061k: x } = { break: 42 };", .property = "break" },
        .{ .source = "var yield; var result; var vals = { yield: 3 }; result = { yield } = vals;", .property = "yield" },
    };

    for (cases) |case| {
        var parsed = try compileForTest(rt, case.source, .{ .mode = .script, .filename = "assignment-valid-property-name.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
        try expectAtomOperandName(rt, &parsed, case.property);
        try expectOpcode(parsed.byteCode(), qop.define_field);
        try expectOpcode(parsed.byteCode(), qop.get_field);
    }
}

test "assignment early errors reject invalid assignment target types" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_][]const u8{
        "/*---\nnegative:\n  phase: parse\n  type: SyntaxError\ninfo: |\n  Static Semantics AssignmentTargetType, Return invalid.\n---*/\nx + y = 1;",
        "/*---\nnegative:\n  phase: parse\n  type: SyntaxError\ninfo: |\n  It is an early Syntax Error if LeftHandSideExpression is neither an ObjectLiteral nor an ArrayLiteral and AssignmentTargetType of LeftHandSideExpression is invalid or strict.\n---*/\ntrue = 42;",
        "/*---\nnegative:\n  phase: parse\n  type: SyntaxError\ninfo: |\n  Static Semantics AssignmentTargetType, Return invalid.\n---*/\n(() => {}) = 1;",
    };

    for (cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "assignment-target-type.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
        try std.testing.expect(parsed.syntax_error.?.message.len > 0);
    }
}

test "async arrow early errors reject await-context parse negatives" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_][]const u8{
        "/*---\nfeatures: [async-functions]\nnegative:\n  phase: parse\n  type: SyntaxError\n---*/\nasync(await) => { }",
        "/*---\nfeatures: [async-functions]\nnegative:\n  phase: parse\n  type: SyntaxError\n---*/\n\\u0061sync () => {}",
    };

    for (cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "async-arrow-early-error.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
        try std.testing.expect(parsed.syntax_error.?.message.len > 0);
    }
}

test "object computed property names parse async arrow and module await expressions" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var async_arrow = try compileForTest(rt, "let o = { [async () => {}]: 1 };", .{ .mode = .script, .filename = "computed-async-arrow.js" });
    defer async_arrow.deinit();
    try std.testing.expect(async_arrow.syntax_error == null);
    try std.testing.expect(async_arrow.hasFeature(.expression));
    try std.testing.expect(async_arrow.hasFeature(.function_));
    try std.testing.expect(async_arrow.hasFeature(.arrow));
    try std.testing.expect(async_arrow.hasFeature(.async_function));
    try std.testing.expect(!async_arrow.hasFeature(.dynamic_import));
    try std.testing.expect(countSubOpcode(async_arrow.byteCode(), engine.bytecode.opcode.ext0_sub.to_propkey) > 0);
    try expectOpcode(async_arrow.byteCode(), qop.define_array_el);
    try std.testing.expect(countFunctionClosures(async_arrow.byteCode()) > 0);
    try expectFunctionKindRecursive(&async_arrow, .async);

    var module_await = try compileForTest(rt, "let o = { [await 9]: 9 };", .{ .mode = .module, .filename = "computed-await.js" });
    defer module_await.deinit();
    try std.testing.expect(module_await.syntax_error == null);
    try std.testing.expect(module_await.hasFeature(.expression));
    try std.testing.expect(module_await.hasFeature(.statement));
    try std.testing.expect(!module_await.hasFeature(.dynamic_import));
    try std.testing.expect(module_await.isModule());
    try expectOpcode(module_await.byteCode(), qop.await);
    try std.testing.expect(countSubOpcode(module_await.byteCode(), engine.bytecode.opcode.ext0_sub.to_propkey) > 0);
    try expectOpcode(module_await.byteCode(), qop.define_array_el);
}

test "class early errors reject class parse negatives" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const source =
        "/*---\n" ++
        "features: [class]\n" ++
        "negative:\n" ++
        "  phase: parse\n" ++
        "  type: SyntaxError\n" ++
        "info: |\n" ++
        "  ClassExpression\n" ++
        "---*/\n" ++
        "class static {}";

    var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "class-early-error.js" });
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error != null);
    try std.testing.expect(parsed.syntax_error.?.message.len > 0);
}

test "module parse mode records import export metadata and strict flag" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "import 'side'; import x, * as ns from 'm' with { type: \"json\" }; import { default as def, y, z as renamed, \"str\" as strLocal } from 'n'; export { x as default }; export { x }; export const c = 1; export const { d: dc, e } = {}; export let [arr] = []; export function f(){} export class C{} export async function af(){} export { y as yy } from 'n2'; export * from 's'; export * as ns2 from 's2'; await 0;",
        .{ .mode = .module, .filename = "mod.js" },
    );
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expect(parsed.isStrict());
    try expectOpcodeRecursive(&parsed, qop.await);
    try expectOpcodeRecursive(&parsed, qop.define_class);
    try std.testing.expect(countFunctionClosures(parsed.byteCode()) > 0);
    const record = parsed.moduleRecord() orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 6), record.requests.len);
    try std.testing.expectEqual(@as(usize, 6), record.imports.len);
    try std.testing.expectEqual(@as(usize, 9), record.exports.len);
    try std.testing.expectEqual(@as(usize, 2), record.indirect_exports.len);
    try std.testing.expectEqual(@as(usize, 1), record.star_exports.len);
    try std.testing.expectEqual(@as(usize, 1), record.import_attributes.len);
    try std.testing.expect(record.has_top_level_await);

    const closure_vars = parsed.closureVars();
    for (record.imports) |entry| {
        try std.testing.expect(entry.var_idx < closure_vars.len);
        const carrier = closure_vars[entry.var_idx];
        try std.testing.expectEqual(entry.local_name, carrier.var_name);
        try std.testing.expectEqual(
            if (entry.is_namespace) function_def.ClosureType.module_decl else function_def.ClosureType.module_import,
            carrier.closureType(),
        );
    }
    for (record.exports) |entry| {
        try std.testing.expect(entry.var_idx < closure_vars.len);
        try std.testing.expectEqual(entry.local_name, closure_vars[entry.var_idx].var_name);
    }
    var found_namespace_reexport = false;
    for (record.indirect_exports) |entry| {
        if (entry.is_namespace) {
            found_namespace_reexport = true;
            try std.testing.expectEqual(core.atom.predefinedId("*", .string).?, entry.import_name);
        }
    }
    try std.testing.expect(found_namespace_reexport);
}

test "module parser preserves regex literals across zod-like lookahead scans" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const source =
        \\const globalConfig = {};
        \\export function helper00(value) { return value; }
        \\export function helper01(value) { return helper00(value); }
        \\export function helper02(value) { return helper01(value); }
        \\export function helper03(value) { return helper02(value); }
        \\export function helper04(value) { return helper03(value); }
        \\export function helper05(value) { return helper04(value); }
        \\export function helper06(value) { return helper05(value); }
        \\export function helper07(value) { return helper06(value); }
        \\export function helper08(value) { return helper07(value); }
        \\export function helper09(value) { return helper08(value); }
        \\export function randomString(length = 10) {
        \\    const chars = "abcdefghijklmnopqrstuvwxyz";
        \\    let str = "";
        \\    for (let i = 0; i < length; i++) {
        \\        str += chars[Math.floor(Math.random() * chars.length)];
        \\    }
        \\    return str;
        \\}
        \\export function esc(str) {
        \\    return JSON.stringify(str);
        \\}
        \\export function slugify(input) {
        \\    return input
        \\        .toLowerCase()
        \\        .trim()
        \\        .replace(/[^\w\s-]/g, "")
        \\        .replace(/[\s_-]+/g, "-")
        \\        .replace(/^-+|-+$/g, "");
        \\}
        \\export const captureStackTrace = ("captureStackTrace" in Error ? Error.captureStackTrace : (..._args) => { });
        \\export const arrowDefault = (value = /[^\w\s-]/g) => value;
        \\export function isObject(data) {
        \\    return typeof data === "object" && data !== null;
        \\}
    ;

    var parsed = try compileForTest(rt, source, .{ .mode = .module, .filename = "zod-regex-lookahead.mjs" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
}

test "parser rescans divide-assign token as regex literal beginning with equals" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const source =
        \\function fromReturn(s) {
        \\    return s.replace(/=/g, "");
        \\}
        \\function fromSwitch(s) {
        \\    switch (s) {
        \\        case "x":
        \\            return s.replace(/=/g, "");
        \\        default:
        \\            return s;
        \\    }
        \\}
        \\function fromDeclarators(s) {
        \\    const stripEquals = /=/g;
        \\    var oneEquals = /=/;
        \\    return s.replace(stripEquals, "").replace(oneEquals, "");
        \\}
        \\globalThis.__eq_regex = [fromReturn, fromSwitch, fromDeclarators];
    ;

    var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "eq-regex-rescan.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
}

test "module import local names are compiled as module var refs" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "import x, { y as renamed } from 'dep'; import * as ns from 'ns'; function f(){ return renamed; } x; ns;",
        .{ .mode = .module, .filename = "import-refs.js" },
    );
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    const fn_bc = parsed.functionBytecode() orelse return error.TestExpectedEqual;
    try std.testing.expect(fn_bc.closureVar().len >= 3);

    const x = try rt.internAtom("x");
    const renamed = try rt.internAtom("renamed");
    const ns = try rt.internAtom("ns");

    var found_x = false;
    var found_renamed = false;
    var found_ns = false;
    for (fn_bc.closureVar()) |cv| {
        found_x = found_x or cv.var_name == x;
        found_renamed = found_renamed or cv.var_name == renamed;
        found_ns = found_ns or cv.var_name == ns;
    }
    try std.testing.expect(found_x);
    try std.testing.expect(found_renamed);
    try std.testing.expect(found_ns);
}

test "module parser rejects duplicate exported names across export forms" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const cases = [_][]const u8{
        "var x; export { x as z }; export * as z from './dep.js';",
        "var x; export default x; export * as default from './dep.js';",
        "export { x as z } from './a.js'; export * as z from './b.js';",
    };

    for (cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .module, .filename = "dup-export.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
    }
}

test "module parser applies the same export-name rules after indexing a large module" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const gpa = std.testing.allocator;

    // 42 export names take the record past the linear scan, so the index
    // starts from both export lists. Each case must end the same way with
    // and without them.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(gpa);
    try many.appendSlice(gpa, "export * as early from './dep.js';\nexport function merged() {}\n");
    for (0..40) |i| try many.print(gpa, "export const n{d} = {d};\n", .{ i, i });
    const many_local_exports = 41;

    const Case = struct { tail: []const u8, exports: usize = 0, duplicate: ?[]const u8 = null, only_indexed: bool = false };
    const cases = [_]Case{
        .{ .tail = "const a = 1; export { a as b, a as c }; export * as star from './dep.js'; export { x as moved } from './dep.js';", .exports = 2 },
        // An exported enum or namespace merges with the export of the same binding.
        .{ .tail = "export enum E { A } export namespace E { export const b = 1; }", .exports = 1 },
        .{ .tail = "export function f() {} export namespace f { export const b = 1; }", .exports = 1 },
        // Exports naming only a type drop out of the record.
        .{ .tail = "interface Shape {} type Id = number; const v = 1; export { Shape, v, Id };", .exports = 1 },
        .{ .tail = "const a = 1; export { a as b, a as b };", .duplicate = "b" },
        .{ .tail = "const a = 1; export { a as b }; export { x as b } from './dep.js';", .duplicate = "b" },
        .{ .tail = "export * as s from './dep.js'; const s = 1; export { s };", .duplicate = "s" },
        .{ .tail = "const a = 1; export { a as E }; export enum E { A }", .duplicate = "E" },
        .{ .tail = "export * as E from './dep.js'; export enum E { A }", .duplicate = "E" },
        // Only the indexed module has these names to collide with.
        .{ .tail = "export { n1 as n39 };", .duplicate = "n39", .only_indexed = true },
        .{ .tail = "export { x as n0 } from './dep.js';", .duplicate = "n0", .only_indexed = true },
        .{ .tail = "export * as n7 from './dep.js';", .duplicate = "n7", .only_indexed = true },
        .{ .tail = "const a = 1; export { a as early };", .duplicate = "early", .only_indexed = true },
        .{ .tail = "export namespace merged { export const b = 1; }", .only_indexed = true },
    };
    for (cases) |case| {
        for ([_][]const u8{ "", many.items }) |head| {
            if (head.len == 0 and case.only_indexed) continue;
            const source = try std.mem.concat(gpa, u8, &.{ head, case.tail });
            defer gpa.free(source);
            var parsed = try compileForTest(rt, source, .{ .mode = .module, .filename = "exports.ts" });
            defer parsed.deinit();
            if (case.duplicate) |name| {
                const diagnostic = parsed.syntax_error orelse return error.TestExpectedSyntaxError;
                const expected = try std.fmt.allocPrint(gpa, "duplicate export '{s}'", .{name});
                defer gpa.free(expected);
                try std.testing.expectEqualStrings(expected, diagnostic.message);
            } else {
                try std.testing.expect(parsed.syntax_error == null);
                const record = parsed.moduleRecord() orelse return error.TestExpectedEqual;
                try std.testing.expectEqual(case.exports + if (head.len == 0) @as(usize, 0) else many_local_exports, record.exports.len);
            }
        }
    }
}

test "module parser validates local export bindings after full body parse" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const valid_cases = [_][]const u8{
        "export { x }; var x;",
        "export { x }; const x = 1;",
        "import { x } from './dep.js'; export { x };",
    };
    for (valid_cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .module, .filename = "valid-local-export.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
    }

    const invalid_cases = [_][]const u8{
        "export { Number };",
        "export { unresolvable };",
    };
    for (invalid_cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .module, .filename = "invalid-local-export.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
    }
}

test "module parser rejects duplicate import attribute keys per with clause" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const invalid_cases = [_][]const u8{
        "import x from './dep.js' with { type: 'json', 'typ\\u0065': '' };",
        "import './dep.js' with { type: 'json', 'type': '' };",
        "export * from './dep.js' with { type: 'json', 'typ\\u0065': '' };",
    };
    for (invalid_cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .module, .filename = "dup-import-attr.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
    }

    var parsed = try compileForTest(
        rt,
        "import a from './a.js' with { type: 'json' }; import b from './b.js' with { type: 'json' };",
        .{ .mode = .module, .filename = "valid-import-attr.js" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
}

test "module parser accepts empty side-effect import attributes" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "import './dep.js' with {};", .{ .mode = .module, .filename = "side-effect-import-attr.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    const record = parsed.moduleRecord() orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), record.requests.len);
}

test "module parser validates string module export names" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const invalid_cases = [_][]const u8{
        "export { \"foo\" as \"bar\" }; function foo() {}",
        "export { Foo as \"\\uD83D\" }; function Foo() {}",
        "export { \"ok\" as \"\\uD83D\" } from './dep.js';",
        "export * as \"\\uD83D\" from './dep.js';",
    };
    for (invalid_cases) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .module, .filename = "invalid-string-export-name.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
    }

    var parsed = try compileForTest(rt, "export { \"ok\" as \"also-ok\" } from './dep.js';", .{ .mode = .module, .filename = "valid-string-export-name.js" });
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);
}

test "module namespace metadata is syntax-driven when the imported name is star" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        \\import { "*" as stringStar } from "./named.js";
        \\import * as namespaceStar from "./namespace.js";
        \\export { "*" as stringOut } from "./named-export.js";
        \\export * as namespaceOut from "./namespace-export.js";
    ,
        .{ .mode = .module, .filename = "star-metadata.mjs" },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.syntax_error == null);

    const record = parsed.moduleRecord() orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 2), record.imports.len);
    try std.testing.expect(!record.imports[0].is_namespace);
    try std.testing.expect(record.imports[1].is_namespace);
    try std.testing.expectEqual(@as(usize, 2), record.indirect_exports.len);
    try std.testing.expect(!record.indirect_exports[0].is_namespace);
    try std.testing.expect(record.indirect_exports[1].is_namespace);
}

test "module parser rejects comma expression as default export expression" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var invalid = try compileForTest(rt, "export default null, null;", .{ .mode = .module, .filename = "invalid-default-export.js" });
    defer invalid.deinit();
    try std.testing.expect(invalid.syntax_error != null);

    var valid = try compileForTest(rt, "export default (null, null);", .{ .mode = .module, .filename = "valid-default-export.js" });
    defer valid.deinit();
    try std.testing.expect(valid.syntax_error == null);
}

test "module parser accepts keyword module export and import names" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "var x; export { x as if, x as import, x as await }; import { if as if_, import as import_, await as await_ } from './dep.js';",
        .{ .mode = .module, .filename = "keyword-module-names.js" },
    );
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    const record = parsed.moduleRecord() orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 3), record.exports.len);
    try std.testing.expectEqual(@as(usize, 3), record.imports.len);
}

test "module parser allows duplicate top-level var declarations" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "var test262; var test262; for (var other; false;) {} for (var other; false;) {}", .{ .mode = .module, .filename = "dup-module-var.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
}

test "module parser hoists block var declarations to module var refs" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "if (true) { var proto = {}; proto; }", .{ .mode = .module, .filename = "block-var-module.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    var found = false;
    for (parsed.closureVars()) |cv| {
        const name = rt.atoms.name(cv.var_name) orelse continue;
        if (std.mem.eql(u8, name, "proto")) {
            try std.testing.expectEqual(function_def.ClosureType.module_decl, cv.closureType());
            try std.testing.expect(!cv.isLexical());
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "direct eval closure seed lowers unresolved read to var ref" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const x_atom = try rt.internAtom("x");
    const seed = [_]parser.EvalClosureSeed{.{
        .var_name = x_atom,
        .closure_type = .arg,
        .var_idx = 7,
        .is_lexical = true,
        .is_const = false,
        .var_kind = .normal,
    }};
    var parsed = try compileForTest(rt, "x", .{ .mode = .eval_direct, .filename = "<eval>", .eval_closure_seed = &seed });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    var x_cv: ?engine.bytecode.function_bytecode.BytecodeClosureVar = null;
    for (parsed.closureVars()) |cv| {
        if (cv.var_name == x_atom) x_cv = cv;
        try std.testing.expect(cv.var_name != atom.ids.ret);
    }
    const resolved_x = x_cv orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(function_def.ClosureType.arg, resolved_x.closureType());
    try std.testing.expectEqual(@as(u16, 7), resolved_x.var_idx);
    const var_ref_reads =
        countOpcode(parsed.byteCode(), op.get_var_ref) +
        countOpcode(parsed.byteCode(), op.get_var_ref_check) +
        countOpcode(parsed.byteCode(), op.get_var_ref0) +
        countOpcode(parsed.byteCode(), op.get_var_ref1) +
        countOpcode(parsed.byteCode(), op.get_var_ref2) +
        countOpcode(parsed.byteCode(), op.get_var_ref3);
    try std.testing.expect(var_ref_reads > 0);
    try std.testing.expectEqual(@as(usize, 0), countVarOpcodeForAtom(&parsed, op.get_var, x_atom));
}

test "direct eval rebuilds private grammar bindings from ordered closure rows" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const near_x = try rt.atoms.newSymbol("#x", .private);
    const method = try rt.atoms.newSymbol("#method", .private);
    const getter = try rt.atoms.newSymbol("#getter", .private);
    const setter = try rt.atoms.newSymbol("#setter", .private);
    const setter_companion = try rt.atoms.newSymbol("#setter<set>", .private);
    const pair = try rt.atoms.newSymbol("#pair", .private);
    const pair_companion = try rt.atoms.newSymbol("#pair<set>", .private);
    const far_x = try rt.atoms.newSymbol("#x", .private);
    try std.testing.expect(near_x != far_x);

    const seeds = [_]parser.EvalClosureSeed{
        .{ .var_name = near_x, .closure_type = .ref, .var_idx = 10, .var_kind = .private_field },
        .{ .var_name = method, .closure_type = .ref, .var_idx = 11, .var_kind = .private_method },
        .{ .var_name = getter, .closure_type = .ref, .var_idx = 12, .var_kind = .private_getter },
        .{ .var_name = setter, .closure_type = .ref, .var_idx = 13, .var_kind = .private_setter },
        .{ .var_name = setter_companion, .closure_type = .ref, .var_idx = 14, .var_kind = .private_setter },
        .{ .var_name = pair, .closure_type = .ref, .var_idx = 15, .var_kind = .private_getter_setter },
        .{ .var_name = pair_companion, .closure_type = .ref, .var_idx = 16, .var_kind = .private_setter },
        .{ .var_name = far_x, .closure_type = .ref, .var_idx = 17, .var_kind = .private_field },
    };
    var parsed = try compileForTest(
        rt,
        "#x in target; #method in target; #getter in target; #setter in target; #pair in target;",
        .{ .mode = .eval_direct, .filename = "<eval>", .eval_closure_seed = &seeds },
    );
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expect(parsed.closureVars().len >= seeds.len);
    for (parsed.closureVars()[0..seeds.len], seeds) |cv, seed| {
        try std.testing.expectEqual(seed.var_name, cv.var_name);
        try std.testing.expectEqual(seed.var_kind, cv.varKind());
    }

    var private_ref_indices: [8]u16 = undefined;
    var private_ref_count: usize = 0;
    var pc: usize = 0;
    while (pc < parsed.byteCode().len) {
        const opcode_id = parsed.byteCode()[pc];
        const ref_index: ?u16 = switch (opcode_id) {
            op.get_var_ref0 => 0,
            op.get_var_ref1 => 1,
            op.get_var_ref2 => 2,
            op.get_var_ref3 => 3,
            op.get_var_ref => readU16AtOpcode(parsed.byteCode(), pc),
            else => null,
        };
        if (ref_index) |index| {
            private_ref_indices[private_ref_count] = index;
            private_ref_count += 1;
        }
        const size = engine.bytecode.opcode.sizeOf(opcode_id);
        if (size == 0 or pc + size > parsed.byteCode().len) return error.TestExpectedEqual;
        pc += size;
    }
    // A setter-only `#setter in` checks the brand through its `<set>` companion.
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 2, 4, 5 }, private_ref_indices[0..private_ref_count]);
}

test "only direct eval enables private grammar from closure seeds" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const private_x = try rt.atoms.newSymbol("#x", .private);
    const seeds = [_]parser.EvalClosureSeed{.{
        .var_name = private_x,
        .closure_type = .ref,
        .var_idx = 0,
        .var_kind = .private_field,
    }};
    const modes = [_]parser.Mode{ .script, .module, .eval_indirect };
    for (modes) |mode| {
        var parsed = try compileForTest(
            rt,
            "#x in target;",
            .{ .mode = mode, .filename = "<not-direct-eval>", .eval_closure_seed = &seeds },
        );
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error != null);
    }
}

test "direct eval ref closure seed preserves table identity only" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const x_atom = try rt.internAtom("x");
    const seed = [_]parser.EvalClosureSeed{.{
        .var_name = x_atom,
        .closure_type = .ref,
        .var_idx = 8,
        .is_lexical = false,
        .is_const = false,
        .var_kind = .normal,
    }};
    var parsed = try compileForTest(rt, "", .{ .mode = .eval_direct, .filename = "<eval>", .eval_closure_seed = &seed });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    for (parsed.closureVars()) |cv| {
        if (cv.var_name != x_atom) continue;
        try std.testing.expectEqual(function_def.ClosureType.ref, cv.closureType());
        try std.testing.expectEqual(@as(u16, 8), cv.var_idx);
        try std.testing.expect(!@hasField(engine.bytecode.function_bytecode.BytecodeClosureVar, "source_depth"));
        return;
    }
    return error.TestExpectedEqual;
}

test "parameter direct eval keeps arg var object ahead of declaration globals" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const seed = [_]parser.EvalClosureSeed{.{
        .var_name = atom.ids.arg_var_object,
        .closure_type = .local,
        .var_idx = 5,
        .is_lexical = false,
        .is_const = false,
        .var_kind = .normal,
    }};
    var parsed = try compileForTest(
        rt,
        "var x = 'arg'; delete x; typeof x;",
        .{
            .mode = .eval_direct,
            .filename = "<eval>",
            .eval_in_parameter_initializer = true,
            .eval_closure_seed = &seed,
        },
    );
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expect(parsed.closureVars().len >= 2);
    try std.testing.expectEqual(atom.ids.arg_var_object, parsed.closureVars()[0].var_name);
    try std.testing.expectEqual(function_def.ClosureType.local, parsed.closureVars()[0].closureType());
    try std.testing.expectEqual(@as(usize, 1), countDynEnvProbe(parsed.byteCode(), .delete));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(parsed.byteCode(), op.define_field));
}

test "QuickJS direct eval destructuring declares through the variable object" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const binding_atom = try rt.internAtom("evalDestructFallback");
    const seed = [_]parser.EvalClosureSeed{.{
        .var_name = atom.ids.var_object,
        .closure_type = .local,
        .var_idx = 7,
        .is_lexical = false,
        .is_const = false,
        .var_kind = .normal,
    }};
    var parsed = try compileForTest(
        rt,
        "var { evalDestructFallback } = { evalDestructFallback: 1 }; (() => evalDestructFallback);",
        .{
            .mode = .eval_direct,
            .filename = "<eval>",
            .eval_closure_seed = &seed,
        },
    );
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);

    // qjs define_var(JS_VAR_DEF_VAR) records the declaration as a
    // JSGlobalVar. It does not manufacture a same-name VarDef beside the
    // captured <var> object.
    for (parsed.varDefs()) |vd| {
        try std.testing.expect(vd.var_name != binding_atom);
    }
    try std.testing.expectEqual(@as(usize, 2), parsed.closureVars().len);
    try std.testing.expectEqual(atom.ids.var_object, parsed.closureVars()[0].var_name);
    try std.testing.expectEqual(function_def.ClosureType.local, parsed.closureVars()[0].closureType());
    try std.testing.expectEqual(binding_atom, parsed.closureVars()[1].var_name);
    try std.testing.expectEqual(function_def.ClosureType.global, parsed.closureVars()[1].closureType());

    const arrow = arrow: {
        for (parsed.constants()) |value| {
            const child = functionBytecodeFromValue(value) orelse continue;
            if (child.closureVar().len == 2) break :arrow child;
        }
        return error.TestExpectedEqual;
    };
    // The escaping arrow first captures the dynamic variable environment,
    // then keeps the ordinary global fallback. This is the exact qjs lookup
    // chain: get_var_ref(<var>), dyn_env_probe(name, read), get_var(name).
    try std.testing.expectEqual(atom.ids.var_object, arrow.closureVar()[0].var_name);
    try std.testing.expectEqual(function_def.ClosureType.ref, arrow.closureVar()[0].closureType());
    try std.testing.expectEqual(@as(u16, 0), arrow.closureVar()[0].var_idx);
    try std.testing.expectEqual(binding_atom, arrow.closureVar()[1].var_name);
    try std.testing.expectEqual(function_def.ClosureType.global_ref, arrow.closureVar()[1].closureType());
    try std.testing.expectEqual(@as(u16, 1), arrow.closureVar()[1].var_idx);
}

test "private strict arguments length reads keep only the actual arity" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var compiled = try compileForTest(rt,
        \\function read(x) { "use strict"; if (x) return arguments.length; return arguments.length + 1; }
        \\function escape() { "use strict"; return [arguments.length, arguments]; }
        \\function change() { "use strict"; arguments.length = 7; return arguments.length; }
        \\function capture() { "use strict"; return [arguments.length, () => arguments]; }
        \\function observed() { "use strict"; eval("arguments.length = 3"); return arguments.length; }
        \\function merged(x) { "use strict"; return (x ? { length: 17 } : arguments).length; }
    , .{ .mode = .script, .filename = "arity.js" });
    defer compiled.deinit();
    const scalar = engine.compiler.resolve_labels.default_layout == .short and engine.compiler.resolve_labels.scalar_arguments_length;
    for ([_][]const u8{ "read", "escape", "change", "capture", "observed", "merged" }, 0..) |name, i| {
        const child = findFunctionConstantNamed(&compiled, rt, name) orelse return error.TestExpectedEqual;
        const optimized = scalar and i == 0;
        const subtype = engine.bytecode.opcode.special_object_subtype;
        try std.testing.expectEqual(@intFromBool(optimized), countSpecialObjectSubtype(child.byteCode(), subtype.arguments_length));
        try std.testing.expectEqual(!optimized, child.executionFlags().snapshots_original_args);
    }
}

test "parser accepts dynamic import call expressions" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var module_parsed = try compileForTest(rt, "try { await import('dep', { with: {} }); } catch (e) {}", .{ .mode = .module, .filename = "dynamic-import.mjs" });
    defer module_parsed.deinit();
    try std.testing.expect(module_parsed.syntax_error == null);

    var script_parsed = try compileForTest(rt, "import('dep',);", .{ .mode = .script, .filename = "dynamic-import.js" });
    defer script_parsed.deinit();
    try std.testing.expect(script_parsed.syntax_error == null);

    var import_meta_arg = try compileForTest(rt, "import(import.meta);", .{ .mode = .module, .filename = "dynamic-import-meta.mjs" });
    defer import_meta_arg.deinit();
    try std.testing.expect(import_meta_arg.syntax_error == null);
    try std.testing.expectEqual(
        @as(usize, 1),
        countSpecialObjectSubtype(import_meta_arg.byteCode(), engine.bytecode.opcode.special_object_subtype.import_meta),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        countSpecialObjectSubtype(import_meta_arg.byteCode(), engine.bytecode.opcode.special_object_subtype.home_object),
    );

    var import_in_arg = try compileForTest(rt, "for (promise = import('dep', 'x' in {}); false;) ;", .{ .mode = .script, .filename = "dynamic-import-in.js" });
    defer import_in_arg.deinit();
    try std.testing.expect(import_in_arg.syntax_error == null);
}

test "dynamic import arguments do not leak anonymous function named evaluation" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "const direct = () => {}; async function fn() { const ns = await import(() => {}); }",
        .{ .mode = .script, .filename = "dynamic-import-name.js" },
    );
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(@as(usize, 1), countOpcodeRecursive(&parsed, op.set_name));
    try std.testing.expectEqual(@as(usize, 1), countOpcodeRecursive(&parsed, op.import));
}

test "parser rejects invalid dynamic import call syntax" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var new_import = try compileForTest(rt, "new import('dep');", .{ .mode = .script, .filename = "bad-dynamic-import.js" });
    defer new_import.deinit();
    try std.testing.expect(new_import.syntax_error != null);

    var escaped_import = try compileForTest(rt, "im\\u0070ort('dep');", .{ .mode = .script, .filename = "escaped-dynamic-import.js" });
    defer escaped_import.deinit();
    try std.testing.expect(escaped_import.syntax_error != null);
}

test "module parser accepts default as explicit namespace export name" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(rt, "export * as default from './dep.js';", .{ .mode = .module, .filename = "default-star.js" });
    defer parsed.deinit();

    try std.testing.expect(parsed.syntax_error == null);
    const record = parsed.moduleRecord() orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), record.star_exports.len);
    try std.testing.expectEqual(@as(usize, 1), record.indirect_exports.len);
    try std.testing.expect(record.indirect_exports[0].is_namespace);
}

test "eval function class private destructuring spread async generator features are recorded" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    var parsed = try compileForTest(
        rt,
        "async function *f(...args) { class C { #x; method(){ return args[0]; } } let {x} = args[0]; yield x; await x; import('m'); }",
        .{ .mode = .eval_direct, .filename = "eval.js" },
    );
    defer parsed.deinit();

    try std.testing.expect(parsed.direct_eval);
    try std.testing.expect(parsed.syntax_error == null);
    try std.testing.expectEqual(parser.CompilePath.normal, parsed.parse_path);
    try std.testing.expect(parsed.hasFeature(.statement));
    try std.testing.expect(parsed.hasFeature(.expression));
    try std.testing.expect(parsed.hasFeature(.function_));
    try std.testing.expect(parsed.hasFeature(.async_function));
    try std.testing.expect(parsed.hasFeature(.generator));
    try std.testing.expect(parsed.hasFeature(.async_generator));
    try std.testing.expect(parsed.hasFeature(.class_));
    try std.testing.expect(parsed.hasFeature(.private_name));
    try std.testing.expect(parsed.hasFeature(.destructuring));
    try std.testing.expect(parsed.hasFeature(.spread_rest));
    try std.testing.expect(parsed.hasFeature(.dynamic_import));
    try std.testing.expect(!parsed.hasFeature(.arrow));
    try expectFunctionKindRecursive(&parsed, .async_generator);
    try expectOpcodeRecursive(&parsed, qop.rest);
    try expectOpcodeRecursive(&parsed, qop.define_class);
    try expectOpcodeRecursive(&parsed, qop.define_private_field);
    try expectOpcodeRecursive(&parsed, qop.define_method);
    try expectOpcodeRecursive(&parsed, qop.yield);
    try expectOpcodeRecursive(&parsed, qop.await);
    try expectOpcodeRecursive(&parsed, qop.import);
}

// F1 — QuickJS-aligned lexer tests (separate file)

// Cut A pin: every construct that mutates label operands or the code tail
// must keep compiling. The incrementally-maintained `FlowTailSummary` and its
// Debug re-derivation oracle are gone (the v2 builder answers the tail
// queries directly), so compiling these snippets IS the assertion; the
// explicit checks only pin that each compile kept succeeding.
test "label/patch/move/truncate corpus keeps compiling after a flow-tail rewrite" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const cases = [_][]const u8{
        // end-targeting loop exit: epilogue must append a landing terminator
        "function f(){ while(1){ break; } } f();",
        // tagged parser label reaches only the whole-function query
        "function f(){ L: { break L; } return 1 } f();",
        // lower-than-watermark patch order: inner break targets outer exit
        "function f(){ outer: while(1){ while(1){ break outer; } } return 4 } f();",
        // placeholder emission + patch (if/else join)
        "function f(x){ if (x) return 2; return 3 } f(1);",
        // both arms terminal, merge reachable only via patched exits
        "function f(x){ if (x) { return 1 } else { return 2 } } f(0);",
        // moved bytecode: for-update clause splice
        "function f(){ for (var i = 0, j = 9; i < 3; i++, j--) {} return j } f();",
        // moved bytecode + direct FunctionDef appends: class field machinery
        "class C { x = 1; static y = 2; m(){ return this.x } } new C().m();",
        // scope_make_ref label operands (captured binding)
        "function f(){ let x = 1; return (function(){ return x })() } f();",
        // gosub/ret (try-finally) and catch operands
        "function f(){ try { return 5 } finally { f.done = 1 } } f();",
        "function f(){ try { throw 1 } catch (e) { return 6 } } f();",
        // raw-label call/delete provenance + optional chain short-circuit
        "function f(a){ return delete a[0] } f([1]);",
        "function f(a){ return a?.b?.() } f(null);",
        // cleanup-only tail (leave_scope/close_loc after the last real op)
        "function f(){ { let x = 1; } } f();",
        // speculative LHS truncation: member/element/compound assignment
        "function f(){ var o = {}; o.a = 7; o[0] = 8; o.a += 1; return o.a } f();",
        // switch fallthrough decisions consult the last-opcode summary
        "function f(x){ switch(x){ case 1: x += 1; case 2: return x; default: return -1 } } f(1);",
        // generator/async epilogues take the jump-aware terminator path
        "function *g(){ while(1){ break; } yield 1; } g();",
        "async function h(){ while(1){ break; } } h();",
    };
    for (cases) |src| {
        var parsed = try compileForTest(rt, src, .{ .mode = .eval_direct, .filename = "flowtail.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
    }
}

// ===== FunctionDef builder emission =====

test "FunctionDef builder emit and deinit releases it" {
    var env = try LexerTestEnv.init();
    defer env.deinit();
    const name = try env.rt.internAtom("test");
    var lex = env.lexer("1 + 2");
    var state = try ParseState.initFromRuntime(&lex, env.rt, env.rt.atoms, name);
    defer state.deinit(env.rt);

    try state.beginBuilderEmissionForTest();
    try std.testing.expect(state.function_def.builder != null);

    const b = state.activeBuilder();
    const label = try Emitter.newLabel(&state);
    try Emitter.jump(&state, qop.goto, label); // marker + 5-byte jump
    try Emitter.op(&state, qop.add); // marker + 1-byte op
    const atom_id = try env.rt.internAtom("s2p_probe");
    try Emitter.opAtom(&state, qop.get_var, atom_id);
    try Emitter.bind(&state, label);
    try Emitter.addSourceMarker(&state, 3, 7);

    try std.testing.expectEqual(@as(u32, 11), b.code_len); // 5 + 1 + 5
    try std.testing.expectEqual(@as(u32, 1), b.atom_len);
    try std.testing.expectEqual(@as(u32, 1), b.label_len);
    try std.testing.expect(b.label_slots[label.index()].flags.bound);
    try std.testing.expectEqual(@as(u32, 11), b.label_slots[label.index()].bound_offset);
    try std.testing.expectEqual(@as(?u32, null), b.last_opcode_pos); // bind invalidates
    // Ordinary builder writes are source-less, exactly like QuickJS emit_op.
    // Only the explicit grammar marker above is retained at the code tail.
    try std.testing.expectEqual(@as(u32, 1), b.source_len);
    try std.testing.expectEqual(@as(u32, 11), b.source_slots[0].temp_offset);
    try std.testing.expectEqual(@as(i32, 3), b.source_slots[0].line);
    try std.testing.expectEqual(@as(i32, 7), b.source_slots[0].col);
    // state.deinit -> function_def.deinit releases the builder; the
    // testing allocator turns any leak into a test failure.
}

/// Count the OCCUPIED entries of the runtime atom table. TGC S3-c retired the
/// retain counter, so the table-level invariant a compile has to satisfy is
/// stated on entries instead of on retains: after a compile product is dropped
/// and collected, the table must be back to the set of entries it had before.
pub fn atomLiveEntryTotal(rt: *const core.JSRuntime) usize {
    var total: usize = 0;
    for (rt.atoms.entries) |entry| total +|= @intFromBool(entry.slotOccupied());
    return total;
}

test "parser releases identifier and private-name token atoms" {
    // qjs `free_token` drops the identifier/private-name atom that
    // `next_token` interned into the token. Without
    // that release every identifier occurrence leaks one atom retain, so the
    // atom table never returns to its pre-compile balance.
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const source =
        \\class ZjsTokenOwnershipProbe {
        \\  #zjsHiddenCounter = 0;
        \\  static zjsStaticSeed = 1;
        \\  zjsBump(zjsAmountArgument) {
        \\    this.#zjsHiddenCounter += zjsAmountArgument;
        \\    return this.#zjsHiddenCounter;
        \\  }
        \\  zjsHas(zjsOtherProbeObject) {
        \\    return #zjsHiddenCounter in zjsOtherProbeObject;
        \\  }
        \\}
        \\function zjsOuterHelperFunction(zjsFirstParameter, zjsSecondParameter) {
        \\  var zjsLocalVariableName = zjsFirstParameter;
        \\  let zjsLexicalBindingName = zjsSecondParameter;
        \\  const zjsConstBindingName = { zjsObjectPropertyKey: zjsLexicalBindingName };
        \\  zjsOuterLabelName: for (var zjsLoopIndexName = 0; zjsLoopIndexName < 2; zjsLoopIndexName++) {
        \\    if (zjsLoopIndexName) continue zjsOuterLabelName;
        \\    break zjsOuterLabelName;
        \\  }
        \\  const zjsArrowExpression = function zjsNamedFunctionExpression(zjsInnerParameter) {
        \\    return zjsInnerParameter + zjsLocalVariableName;
        \\  };
        \\  return zjsArrowExpression(zjsConstBindingName.zjsObjectPropertyKey);
        \\}
        \\new ZjsTokenOwnershipProbe().zjsBump(zjsOuterHelperFunction(1, 2));
    ;

    // One warm-up compile publishes every atom this source keeps alive for
    // the process (filenames, interned literals reused by the table), so the
    // measured window sees only the per-compile balance.
    {
        var warmup = try compileForTest(rt, source, .{ .mode = .script, .filename = "token-ownership.js" });
        defer warmup.deinit();
        try std.testing.expect(warmup.syntax_error == null);
    }
    // The compile product's atom retains are owned by its FunctionBytecodes,
    // which the tracer reclaims on its own schedule rather than at the release
    // above. Both the baseline and the measurement therefore have to be taken
    // after a collection, or `before` still carries the warm-up's retains and
    // `after` carries two compiles' worth. Nothing here is held past the
    // release, so the compile products are unreachable and need no root frame.
    reclaimNow(rt);

    const before = atomLiveEntryTotal(rt);
    {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "token-ownership.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
    }
    reclaimNow(rt);
    const after = atomLiveEntryTotal(rt);
    try std.testing.expectEqual(before, after);
}

test "parser releases module and import-attribute token atoms" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const source =
        \\import zjsDefaultBindingName from "./zjs-token-module.js" with { type: "zjsAttrValue" };
        \\import { zjsNamedExportName as zjsRenamedLocalName } from "./zjs-token-other.js";
        \\import * as zjsNamespaceBindingName from "./zjs-token-third.js";
        \\export { zjsRenamedLocalName as zjsPublicExportName };
        \\export * as zjsStarNamespaceName from "./zjs-token-fourth.js";
        \\export function zjsExportedFunctionName(zjsExportedParameterName) {
        \\  return zjsExportedParameterName;
        \\}
        \\zjsDefaultBindingName;
        \\zjsNamespaceBindingName;
    ;

    {
        var warmup = try compileForTest(rt, source, .{ .mode = .module, .filename = "token-ownership-module.js" });
        defer warmup.deinit();
        try std.testing.expect(warmup.syntax_error == null);
    }
    // Module records own atoms too, and are equally reclaimed by the trace
    // rather than by the release above; both samples bracket a collection.
    reclaimNow(rt);

    const before = atomLiveEntryTotal(rt);
    {
        var parsed = try compileForTest(rt, source, .{ .mode = .module, .filename = "token-ownership-module.js" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
    }
    reclaimNow(rt);
    const after = atomLiveEntryTotal(rt);
    try std.testing.expectEqual(before, after);
}

test "parser returns the atom table to balance across every token-bearing construct" {
    // Wider guard for the same `free_token` contract: each source exercises a
    // different parse path that takes an identifier/private-name atom out of a
    // token (declarations, patterns, class bodies, labels, modules, TS enum and
    // namespace). Any path that forgets to retain-then-release shows up as a
    // non-zero delta over an identical second compile.
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const Case = struct { src: []const u8, file: []const u8, mode: parser.Mode };
    const cases = [_]Case{
        .{ .src = "var { zjsAlphaKey: zjsAlphaTarget = 1, ...zjsRestBinding } = zjsSourceObject; var [zjsFirstElem, [zjsNestedElem] = [], ...zjsTailElems] = zjsArraySource;", .file = "bal-pattern.js", .mode = .script },
        .{ .src = "const zjsObjLit = { zjsPlainKey: 1, zjsShorthandKey, get zjsGetterName() { return 1 }, set zjsSetterName(zjsSetterParam) {}, [zjsComputedKeyExpr]: 2, zjsMethodName(zjsMethodParam) { return zjsMethodParam }, *zjsGenName() { yield 1 }, async zjsAsyncName() {} };", .file = "bal-objlit.js", .mode = .script },
        .{ .src = "class ZjsBigClass extends ZjsBaseClass { #zjsPrivField = 1; static #zjsStaticPriv = 2; #zjsPrivMethod() { return this.#zjsPrivField } get #zjsPrivGetter() { return 1 } static { ZjsBigClass.zjsStaticInit = 1; } zjsPub = 3; static zjsStaticPub = 4; constructor(zjsCtorParam) { super(zjsCtorParam); } }", .file = "bal-class.js", .mode = .script },
        .{ .src = "function* zjsGenFn(zjsGenParam = zjsDefaultExpr) { yield* zjsDelegateIter; } async function zjsAsyncFn(zjsAsyncParam) { for await (const zjsAwaitItem of zjsAsyncIterable) { await zjsAwaitItem; } }", .file = "bal-generator.js", .mode = .script },
        .{ .src = "try { zjsRiskyCall(); } catch (zjsCaughtError) { zjsHandle(zjsCaughtError); } finally { zjsCleanupCall(); } try { zjsOther(); } catch { }", .file = "bal-try.js", .mode = .script },
        .{ .src = "zjsOuterLbl: for (const zjsForOfItem of zjsIterableSource) { zjsInnerLbl: for (var zjsForInKey in zjsObjectSource) { if (zjsForInKey) continue zjsOuterLbl; else break zjsInnerLbl; } } do { zjsBodyCall(); } while (zjsCondCall());", .file = "bal-label.js", .mode = .script },
        .{ .src = "switch (zjsSwitchDisc) { case zjsCaseOne: zjsBodyOne(); break; case zjsCaseTwo: default: zjsBodyTwo(); }", .file = "bal-switch.js", .mode = .script },
        .{ .src = "const zjsArrowOne = (zjsArrowParamA, zjsArrowParamB = 2, ...zjsArrowRest) => zjsArrowParamA; const zjsArrowTwo = async (zjsAsyncArrowParam) => { return zjsAsyncArrowParam; }; zjsTagFn`zjsRawText${zjsInterpValue}more`;", .file = "bal-arrow.js", .mode = .script },
        .{ .src = "zjsOptionalBase?.zjsOptionalProp?.[zjsOptionalIndex]?.(zjsOptionalArg); zjsSpreadTarget(...zjsSpreadArgs); new zjsCtorName(...zjsCtorArgs); delete zjsDeleteTarget.zjsDeleteProp; typeof zjsTypeofOperand;", .file = "bal-optional.js", .mode = .script },
        .{ .src = "with (zjsWithObject) { zjsWithBody(); } function zjsSloppyOuter() { var zjsHoistedVar; { function zjsAnnexBFn() {} } return zjsAnnexBFn; }", .file = "bal-with.js", .mode = .script },
        .{ .src = "enum ZjsEnumName { ZjsMemberA, ZjsMemberB = 5, ZjsMemberC = \"zjsStr\" } namespace ZjsNamespaceName { export const zjsNsConst = 1; }", .file = "bal-enum.ts", .mode = .script },
        .{ .src = "function zjsUsingHost() { { using zjsUsingBinding = zjsDisposable; } } zjsUsingHost();", .file = "bal-using.js", .mode = .script },
        .{ .src = "import zjsDefB, { zjsNamedB as zjsAliasB, \"zjsStringName\" as zjsStrAlias } from \"./m1.js\"; export { zjsAliasB as zjsOutName, zjsStrAlias }; export default function zjsDefaultExport() {}", .file = "bal-import.js", .mode = .module },
        .{ .src = "export * from \"./m2.js\"; export * as zjsStarNs from \"./m3.js\"; import * as zjsNsB from \"./m4.js\" with { type: \"zjsAttrV\" }; export const zjsExportedConst = zjsNsB;", .file = "bal-export.js", .mode = .module },
    };

    for (cases, 0..) |c, index| {
        const options: parser.Options = .{ .mode = c.mode, .filename = c.file };
        {
            var warmup = try compileForTest(rt, c.src, options);
            defer warmup.deinit();
            try std.testing.expect(warmup.syntax_error == null);
        }
        // Both samples bracket a collection: the atoms are owned by the
        // compile product's FunctionBytecodes and module record, which the
        // tracer -- not the release above -- decides to reclaim.
        reclaimNow(rt);
        const before = atomLiveEntryTotal(rt);
        {
            var parsed = try compileForTest(rt, c.src, options);
            defer parsed.deinit();
            try std.testing.expect(parsed.syntax_error == null);
        }
        reclaimNow(rt);
        const after = atomLiveEntryTotal(rt);
        if (before != after) {
            std.debug.print("atom balance case {d} ({s}): before={d} after={d}\n", .{ index, c.file, before, after });
            return error.TestExpectedEqual;
        }
    }
}

/// Four-ledger phase-boundary ownership accounting, shared by the parse-only
/// test below and the compile-only test in src/tests/bytecode.zig.
///
/// The atom-balance tests above prove only that the END state balances. The
/// identifier/private-name token leak (qjs:22190) showed why that is not
/// enough: a long-lived leak masks ownership bugs, and "the final GC balances"
/// says nothing about the intermediate stages. This harness samples four
/// ledgers at four boundaries — after parse, after resolve_variables, after
/// final emit, after discarding temporaries — plus a terminal sample once the
/// artifact itself is released:
///
///   ATOM         created / transferred / escaped / released / outstanding
///   RELOC        created / bound / resolved / discarded / outstanding
///   BUILDER      allocated / owned / committed / released
///   SOURCE/EVENT created / attached / committed / discarded
///
/// The criterion is not "final zero" but monotone ownership convergence: at
/// every boundary the outstanding set must be exactly the set the next stage is
/// entitled to consume. `outstanding` is measured (atom-table strong refs,
/// runtime allocation counters); everything else is derived from structures that
/// already exist, each derivation naming the production release path it
/// mirrors. Nothing here may be relaxed to make a boundary pass: a boundary
/// that does not converge is a finding.
pub const phase_ownership = struct {
    const dump_phase_ledgers = false;

    pub const Tier = enum {
        /// No nested function/class syntax: no child FunctionDef and no
        /// published FunctionBytecode, so the structural census sees every
        /// owner and the ATOM ledger holds with exact equality at all four
        /// boundaries. These shapes also carry the isolated resolve_variables
        /// boundary, which children make unreachable.
        exact_leaf,
        /// Production script-root policy: top-level functions become child
        /// FunctionDefs that finalization materialises into published
        /// FunctionBytecodes. The census stops at a published FB, so this tier
        /// measures the FB-resident residual instead.
        nested_function_bytecode,
    };

    pub const Shape = struct {
        name: []const u8,
        tier: Tier,
        source: []const u8,
    };

    pub const shapes = [_]Shape{
        .{
            .name = "leaf-declarations-patterns-shadowing",
            .tier = .exact_leaf,
            .source =
            \\var zjsPhaseLedgerVarBindingAlpha = 1;
            \\let zjsPhaseLedgerLetBindingBeta = 2;
            \\const zjsPhaseLedgerConstBindingGamma = 3;
            \\var {
            \\  zjsPhaseLedgerObjectPatternKey: zjsPhaseLedgerObjectPatternTarget = zjsPhaseLedgerObjectDefaultValue,
            \\  ...zjsPhaseLedgerObjectRestBinding
            \\} = zjsPhaseLedgerObjectPatternSource;
            \\var [
            \\  zjsPhaseLedgerArrayHeadBinding = zjsPhaseLedgerArrayDefaultValue,
            \\  ,
            \\  ...zjsPhaseLedgerArrayRestBinding
            \\] = zjsPhaseLedgerArrayPatternSource;
            \\{
            \\  let zjsPhaseLedgerShadowedBindingName = zjsPhaseLedgerLetBindingBeta;
            \\  {
            \\    const zjsPhaseLedgerShadowedBindingName = zjsPhaseLedgerConstBindingGamma;
            \\    zjsPhaseLedgerShadowedBindingName;
            \\  }
            \\  zjsPhaseLedgerShadowedBindingName;
            \\}
            \\(zjsPhaseLedgerVarBindingAlpha, zjsPhaseLedgerLetBindingBeta, zjsPhaseLedgerConstBindingGamma);
            ,
        },
        .{
            .name = "leaf-control-relocations",
            .tier = .exact_leaf,
            .source =
            \\zjsPhaseLedgerOuterForInLabel:
            \\for (var zjsPhaseLedgerForInKeyName in zjsPhaseLedgerForInSourceObject) {
            \\  if (zjsPhaseLedgerForInKeyName) continue zjsPhaseLedgerOuterForInLabel;
            \\  break zjsPhaseLedgerOuterForInLabel;
            \\}
            \\zjsPhaseLedgerOuterForOfLabel:
            \\for (let zjsPhaseLedgerForOfValueName of zjsPhaseLedgerForOfSourceIterable) {
            \\  if (zjsPhaseLedgerForOfValueName) break zjsPhaseLedgerOuterForOfLabel;
            \\}
            \\do {
            \\  zjsPhaseLedgerDoWhileCounter = zjsPhaseLedgerDoWhileCounter + 1;
            \\} while (zjsPhaseLedgerDoWhileCondition);
            \\switch (zjsPhaseLedgerSwitchDiscriminant) {
            \\  case zjsPhaseLedgerSwitchCaseValue:
            \\    zjsPhaseLedgerSwitchCaseResult = 1;
            \\    break;
            \\  default:
            \\    zjsPhaseLedgerSwitchDefaultResult = 2;
            \\}
            \\try {
            \\  zjsPhaseLedgerTryOperation();
            \\} catch (zjsPhaseLedgerCaughtExceptionName) {
            \\  zjsPhaseLedgerCatchSink = zjsPhaseLedgerCaughtExceptionName;
            \\} finally {
            \\  zjsPhaseLedgerFinallyOperation();
            \\}
            ,
        },
        .{
            .name = "leaf-properties-optional-template",
            .tier = .exact_leaf,
            .source =
            \\let zjsPhaseLedgerShorthandPropertyName = 2;
            \\let zjsPhaseLedgerComputedPropertyKeyName = "zjsPhaseLedgerComputedProperty";
            \\const zjsPhaseLedgerObjectLiteralName = {
            \\  zjsPhaseLedgerPlainPropertyName: 1,
            \\  zjsPhaseLedgerShorthandPropertyName,
            \\  [zjsPhaseLedgerComputedPropertyKeyName]: 3
            \\};
            \\zjsPhaseLedgerObjectLiteralName.zjsPhaseLedgerPlainPropertyName;
            \\zjsPhaseLedgerObjectLiteralName[zjsPhaseLedgerComputedPropertyKeyName];
            \\zjsPhaseLedgerObjectLiteralName?.zjsPhaseLedgerOptionalPropertyName?.[zjsPhaseLedgerOptionalElementKey];
            \\zjsPhaseLedgerObjectLiteralName?.zjsPhaseLedgerOptionalMethodName?.(zjsPhaseLedgerOptionalCallArgument);
            \\const zjsPhaseLedgerTemplateResultName = `zjsPhaseLedgerTemplateHead${zjsPhaseLedgerObjectLiteralName.zjsPhaseLedgerPlainPropertyName}zjsPhaseLedgerTemplateTail${zjsPhaseLedgerShorthandPropertyName}`;
            \\typeof zjsPhaseLedgerTypeofOperandName;
            \\delete zjsPhaseLedgerObjectLiteralName.zjsPhaseLedgerPlainPropertyName;
            \\(zjsPhaseLedgerTemplateResultName, zjsPhaseLedgerObjectLiteralName, zjsPhaseLedgerShorthandPropertyName);
            ,
        },
        .{
            .name = "nested-function-bytecode",
            .tier = .nested_function_bytecode,
            // Tier 2 runs the production script-root policy: each top-level
            // function is a child FunctionDef that finalization materialises
            // into a published FunctionBytecode. The census walks child_list but
            // deliberately stops at a published FB, so this shape measures the
            // FB-resident residual — zero until the emit boundary, then a
            // constant that must survive the temporaries discard and go back to
            // zero when the artifact is released.
            .source =
            \\function zjsPhaseLedgerOuterFunctionDeclaration(zjsPhaseLedgerOuterFunctionParameter) {
            \\  const zjsPhaseLedgerNestedFunctionExpressionBinding = function zjsPhaseLedgerNamedNestedFunctionExpression(zjsPhaseLedgerNestedFunctionParameter) {
            \\    zjsPhaseLedgerNestedLoopLabel:
            \\    for (let zjsPhaseLedgerNestedLoopIndex = 0; zjsPhaseLedgerNestedLoopIndex < 2; zjsPhaseLedgerNestedLoopIndex++) {
            \\      try {
            \\        if (zjsPhaseLedgerNestedLoopIndex) break zjsPhaseLedgerNestedLoopLabel;
            \\      } finally {
            \\        zjsPhaseLedgerNestedFinallySink = zjsPhaseLedgerNestedLoopIndex;
            \\      }
            \\    }
            \\    return zjsPhaseLedgerNestedFunctionParameter + zjsPhaseLedgerOuterFunctionParameter;
            \\  };
            \\  return zjsPhaseLedgerNestedFunctionExpressionBinding(zjsPhaseLedgerOuterFunctionParameter);
            \\}
            \\zjsPhaseLedgerTopLevelLoopLabel:
            \\for (var zjsPhaseLedgerTopLevelIndex = 0; zjsPhaseLedgerTopLevelIndex < 2; zjsPhaseLedgerTopLevelIndex++) {
            \\  try {
            \\    if (zjsPhaseLedgerTopLevelIndex) continue zjsPhaseLedgerTopLevelLoopLabel;
            \\    break zjsPhaseLedgerTopLevelLoopLabel;
            \\  } finally {
            \\    zjsPhaseLedgerTopLevelFinallySink = zjsPhaseLedgerTopLevelIndex;
            \\  }
            \\}
            \\zjsPhaseLedgerOuterFunctionDeclaration(zjsPhaseLedgerTopLevelCallArgument);
            ,
        },
    };

    pub const RelocLedger = struct {
        created: usize,
        bound: usize,
        resolved: usize,
        discarded: usize,
        outstanding: usize,
        pending_fixups: usize,
    };

    pub const BuilderLedger = struct {
        allocated: usize,
        owned: usize,
        committed: usize,
        released: usize,
    };

    pub const SourceLedger = struct {
        created: usize,
        attached: usize,
        committed: usize,
        discarded: usize,
        outstanding: usize,
    };

    pub const Snapshot = struct {
        reloc: RelocLedger,
        builder: BuilderLedger,
        source: SourceLedger,
    };

    pub const CodePhase = enum {
        phase1,
        final,
    };

    const Baseline = struct {
        acquisitions: usize,
        releases: usize,
        allocation_count: usize,

        /// Runtime allocation diagnostics split call counters by shape: a
        /// single-object `create` bumps create_calls, a slice `alloc` bumps
        /// alloc_calls, and both bump the live allocation_count (runtime_alloc.zig
        /// recordAlloc/recordFree). The builder ledger must therefore sum both
        /// entry points, or a FunctionDef child — allocated through `create` —
        /// breaks the owned == allocated - released identity.
        fn capture(rt: *const core.JSRuntime) Baseline {
            return .{
                .acquisitions = rt.allocation_diagnostics.alloc_calls + rt.allocation_diagnostics.create_calls,
                .releases = rt.allocation_diagnostics.free_calls + rt.allocation_diagnostics.destroy_calls,
                .allocation_count = rt.allocation_diagnostics.allocation_count,
            };
        }
    };

    const CodeCensus = struct {
        label_markers: usize = 0,
        label_operands: usize = 0,
        valid: bool = true,
    };

    // TGC S3-c: the atom ledger of this census measured `DynamicAtom.ref_count`
    // against a structural owner-slot walk. The tracer has no counterpart to
    // the measured half (an id stored in N owner slots is still ONE table
    // entry), so the ledger was retired together with the counter; the
    // table-level invariant it guarded now lives in the
    // `atomLiveEntryTotal` balance tests above. The reloc / builder / source
    // ledgers are unchanged.

    fn pendingFixupCount(state: *const ParseState) usize {
        var count = state.break_fixups.items.len + state.continue_fixups.items.len;
        for (state.label_frames.items) |frame| {
            count += frame.break_fixups.items.len + frame.continue_fixups.items.len;
        }
        return count;
    }

    fn formatHasLabelOperand(format: engine.bytecode.opcode.Format) bool {
        return switch (format) {
            .label8, .label16, .label, .atom_label_u8, .atom_label_u16, .label_u16 => true,
            else => false,
        };
    }

    fn censusCode(code: []const u8, phase: CodePhase) CodeCensus {
        // The phase-1 walk mirrors resolve_labels' instruction-sized OP_label
        // consumption. The final view cannot count raw OP_label ids because
        // that numeric range aliases final opcodes; reaching that view is the
        // structural proof that markers were discarded. Label-format opcodes
        // other than the marker are the resolved jump census.
        var result = CodeCensus{};
        var pc: usize = 0;
        while (pc < code.len) {
            const op_id = code[pc];
            const size: usize = switch (phase) {
                .phase1 => engine.bytecode.opcode.sizeOfPhase1(op_id),
                .final => engine.bytecode.opcode.sizeOf(op_id),
            };
            if (size == 0 or pc + size > code.len) {
                result.valid = false;
                return result;
            }
            const format = switch (phase) {
                .phase1 => engine.bytecode.opcode.formatOfPhase1(op_id),
                .final => engine.bytecode.opcode.formatOf(op_id),
            };
            if (phase == .phase1 and op_id == op.label) {
                result.label_markers += 1;
            } else if (formatHasLabelOperand(format)) {
                result.label_operands += 1;
            }
            pc += size;
        }
        return result;
    }

    /// Relocations the parser produced, over the whole FunctionDef tree: the
    /// live population the resolver must consume before the artifact exists.
    fn builderRelocCount(fd: *const engine.bytecode.FunctionDef) usize {
        var count: usize = if (fd.builder) |b| b.reloc_len else 0;
        for (fd.child_list) |child| count += builderRelocCount(child);
        return count;
    }

    /// Source markers the parser produced, over the whole FunctionDef tree.
    fn builderSourceCount(fd: *const engine.bytecode.FunctionDef) usize {
        var count: usize = if (fd.builder) |b| b.source_len else 0;
        for (fd.child_list) |child| count += builderSourceCount(child);
        return count;
    }

    pub const Window = struct {
        rt: *core.JSRuntime,
        shape: *const Shape,
        baseline: Baseline,
        /// The published root, rooted from `finalize` until `releaseArtifact`.
        fb: ?*engine.bytecode.FunctionBytecode,
        fb_root: core.JSValue,
        fb_scope: core.runtime.ValueRootScope(1),
        lex: QjsLexer,
        state: ParseState,
        artifact_live: bool,
        lexer_live: bool,
        state_live: bool,
        b1_reloc_created: usize,
        b1_source_created: usize,

        pub fn init(self: *Window, rt: *core.JSRuntime, shape: *const Shape) !void {
            // TGC S3-c: atom entries are reclaimed by the collector now, so a
            // major inside the measured window can drop the runtime's LIVE
            // allocation count below a baseline that still counted atom
            // spellings nothing names. Collect first, then measure.
            _ = try rt.collectForTest();
            self.* = .{
                .rt = rt,
                .shape = shape,
                .baseline = Baseline.capture(rt),
                .fb = null,
                .fb_root = core.JSValue.undefinedValue(),
                .fb_scope = .{},
                .lex = undefined,
                .state = undefined,
                .artifact_live = false,
                .lexer_live = false,
                .state_live = false,
                .b1_reloc_created = 0,
                .b1_source_created = 0,
            };

            self.artifact_live = true;
            errdefer self.deinit();

            self.lex = QjsLexer.init(std.testing.allocator, rt.atoms, shape.source);
            self.lexer_live = true;
            // `initWithRuntime` carries the JSContext-equivalent the parser
            // needs for runtime-owned constants.
            self.state = try ParseState.initWithRuntime(rt, &self.lex, atom.ids.empty_string);
            self.state_live = true;
            self.state.function_def.is_eval = true;
            self.state.function_def.is_global_var = true;
            // Tier 1 sources declare no function, so the root stays childless
            // and `resolve_variables` / `resolve_labels` can be driven one at
            // a time. Tier 2 sources declare one; every top-level function is
            // a child FunctionDef that finalization later materializes into a
            // published FunctionBytecode.
            self.state.top_level_lexical_as_global_ref = true;
            try parser_core.parseDirectives(&self.state);
            try parser_core.parseProgramStatements(&self.state, .{ .func = true, .func_with_label = true, .other = true });
            try self.state.emitReturnUndefined();
            try std.testing.expectEqual(t.Kind.eof, self.state.token.kind);
        }

        pub fn deinit(self: *Window) void {
            self.discardTemporaries();
            self.releaseArtifact();
        }

        pub fn discardTemporaries(self: *Window) void {
            if (self.state_live) {
                self.state.deinit(self.rt);
                self.state_live = false;
            }
            if (self.lexer_live) {
                self.lex.deinit();
                self.lexer_live = false;
            }
        }

        /// Publish the root through the production finalizer; the artifact
        /// stays rooted until `releaseArtifact`.
        pub fn finalize(self: *Window, realm: *core.RealmContext) !void {
            const artifacts = try engine.bytecode.pipeline.finalize.createFunctionBytecode(
                &self.state.function_def,
                .{ .realm = realm },
            );
            self.fb = &artifacts[0];
            self.fb_root = core.JSValue.functionBytecode(&artifacts[0].header);
            self.fb_scope = core.runtime.rootValues(.{&self.fb_root});
            self.fb_scope.activate(self.rt);
        }

        /// Source markers retained by lowering: one pc2line entry each.
        fn finalSourceCount(self: *Window) !usize {
            const fb = self.fb orelse return 0;
            if (fb.pc2lineBuf().len == 0) return 0;
            const slots = try engine.bytecode.pipeline.pc2line.decode(
                std.testing.allocator,
                .{ .bytes = fb.pc2lineBuf(), .memory = self.rt.nativeAllocator() },
            );
            defer std.testing.allocator.free(slots);
            return slots.len;
        }

        pub fn releaseArtifact(self: *Window) void {
            if (!self.artifact_live) return;
            if (self.fb != null) {
                self.fb_scope.deactivate(self.rt);
                self.fb = null;
            }
            self.artifact_live = false;
            // TGC S3-c: dropping the last holder no longer retires the atom
            // entries this window interned; the collector does. The terminal
            // sample asserts the window is back to zero live allocations, so
            // the collection has to happen before it is taken.
            _ = self.rt.collectForTest() catch |err| std.debug.panic("collectForTest: {s}", .{@errorName(err)});
        }

        pub fn sampleB1(self: *Window) !Snapshot {
            self.b1_reloc_created = builderRelocCount(&self.state.function_def);
            self.b1_source_created = builderSourceCount(&self.state.function_def);
            return self.sample(.phase1);
        }

        pub fn sample(self: *Window, phase: CodePhase) !Snapshot {
            const code_census = switch (phase) {
                // Before lowering the relocation population lives in the
                // Builder, not in any byte stream.
                .phase1 => CodeCensus{
                    .label_markers = if (self.state_live) builderRelocCount(&self.state.function_def) else 0,
                },
                .final => if (self.fb) |fb| censusCode(fb.byteCode(), .final) else CodeCensus{},
            };
            try std.testing.expect(code_census.valid);
            const fixups = if (self.state_live) pendingFixupCount(&self.state) else 0;
            // Bound subtracts the State fixup lists that Parser.State.deinit
            // would discard. Discarded is the B1 marker census minus markers
            // still present; outstanding adds both live mechanisms.
            const reloc_created = if (self.artifact_live) self.b1_reloc_created else 0;
            const reloc_bound = if (reloc_created >= fixups) reloc_created - fixups else 0;
            const reloc_discarded = if (self.b1_reloc_created >= code_census.label_markers)
                self.b1_reloc_created - code_census.label_markers
            else
                0;

            const acquisitions = self.rt.allocation_diagnostics.alloc_calls + self.rt.allocation_diagnostics.create_calls;
            const releases = self.rt.allocation_diagnostics.free_calls + self.rt.allocation_diagnostics.destroy_calls;
            try std.testing.expect(acquisitions >= self.baseline.acquisitions);
            try std.testing.expect(releases >= self.baseline.releases);
            try std.testing.expect(self.rt.allocation_diagnostics.allocation_count >= self.baseline.allocation_count);
            const builder_allocated = acquisitions - self.baseline.acquisitions;
            const builder_released = releases - self.baseline.releases;
            const builder_owned = self.rt.allocation_diagnostics.allocation_count - self.baseline.allocation_count;

            // The published FunctionBytecode owns the retained markers as its
            // pc2line table; discarded is the B1 marker census minus the
            // markers retained by lowering.
            const source_created = switch (phase) {
                .phase1 => if (self.state_live) builderSourceCount(&self.state.function_def) else 0,
                .final => try self.finalSourceCount(),
            };
            const source_discarded = if (self.b1_source_created >= source_created)
                self.b1_source_created - source_created
            else
                0;

            return .{
                .reloc = .{
                    .created = reloc_created,
                    .bound = reloc_bound,
                    .resolved = code_census.label_operands,
                    .discarded = reloc_discarded,
                    .outstanding = code_census.label_markers + fixups,
                    .pending_fixups = fixups,
                },
                .builder = .{
                    .allocated = builder_allocated,
                    .owned = builder_owned,
                    .committed = 0,
                    .released = builder_released,
                },
                .source = .{
                    .created = source_created,
                    .attached = source_created,
                    .committed = if (self.fb) |fb| fb.pc2lineBuf().len else 0,
                    .discarded = source_discarded,
                    .outstanding = source_created,
                },
            };
        }
    };

    pub fn warmRuntime(rt: *core.JSRuntime, shape: *const Shape) !void {
        // Atom-table entry/index capacity is runtime-resident rather than a
        // compile owner. Prime it before Baseline.capture so the measured
        // window contains only allocations attributable to this compile.
        var warm: Window = undefined;
        try warm.init(rt, shape);
        warm.deinit();
    }

    pub fn setBuilderCommitted(snapshot: *Snapshot, committed: usize) void {
        // Before B4 the committed allocation count is derived from the B4
        // artifact-only observation; B4 itself checks that prediction exactly.
        snapshot.builder.committed = committed;
    }

    pub fn expectCommon(snapshot: Snapshot) !void {
        try std.testing.expect(snapshot.builder.allocated >= snapshot.builder.released);
        try std.testing.expectEqual(
            snapshot.builder.owned,
            snapshot.builder.allocated - snapshot.builder.released,
        );
        try std.testing.expect(snapshot.builder.committed <= snapshot.builder.owned);
        try std.testing.expectEqual(snapshot.source.outstanding, snapshot.source.created);
        try std.testing.expectEqual(snapshot.source.outstanding, snapshot.source.attached);
    }

    pub fn expectB1(snapshot: Snapshot) !void {
        try expectCommon(snapshot);
        try std.testing.expectEqual(@as(usize, 0), snapshot.reloc.pending_fixups);
        try std.testing.expectEqual(snapshot.reloc.created, snapshot.reloc.outstanding);
        try std.testing.expectEqual(@as(usize, 0), snapshot.reloc.discarded);
        try std.testing.expectEqual(@as(usize, 0), snapshot.source.discarded);
        try std.testing.expectEqual(@as(usize, 0), snapshot.source.committed);
    }

    pub fn expectB3(b1: Snapshot, b3: Snapshot) !void {
        try expectCommon(b3);
        try std.testing.expectEqual(@as(usize, 0), b3.reloc.outstanding);
        try std.testing.expectEqual(@as(usize, 0), b3.reloc.pending_fixups);
        try std.testing.expectEqual(b1.reloc.created, b3.reloc.discarded);
        try expectSourceFromB1(b1, b3);
        if (b3.source.outstanding != 0) try std.testing.expect(b3.source.committed > 0);
    }

    pub fn expectB4(b1: Snapshot, b3: Snapshot, b4: Snapshot) !void {
        try expectCommon(b4);
        try std.testing.expectEqual(@as(usize, 0), b4.reloc.outstanding);
        try std.testing.expectEqual(@as(usize, 0), b4.reloc.pending_fixups);
        try std.testing.expectEqual(b1.reloc.created, b4.reloc.discarded);
        try std.testing.expect(b4.builder.owned <= b3.builder.owned);
        try std.testing.expectEqual(b4.builder.owned, b4.builder.committed);
        try expectSourceFromB1(b1, b4);
    }

    pub fn expectSourceFromB1(b1: Snapshot, current: Snapshot) !void {
        try std.testing.expect(current.source.outstanding <= b1.source.created);
        try std.testing.expectEqual(
            b1.source.created,
            current.source.outstanding + current.source.discarded,
        );
    }

    pub fn expectTerminal(snapshot: Snapshot) !void {
        try expectCommon(snapshot);
        try std.testing.expectEqual(@as(usize, 0), snapshot.reloc.created);
        try std.testing.expectEqual(@as(usize, 0), snapshot.reloc.outstanding);
        try std.testing.expectEqual(@as(usize, 0), snapshot.builder.owned);
        try std.testing.expectEqual(@as(usize, 0), snapshot.builder.committed);
        try std.testing.expectEqual(@as(usize, 0), snapshot.source.created);
        try std.testing.expectEqual(@as(usize, 0), snapshot.source.outstanding);
        try std.testing.expectEqual(@as(usize, 0), snapshot.source.committed);
    }

    pub fn publishedFunctionBytecodeCount(window: *const Window) usize {
        const fb = window.fb orelse return 0;
        var count: usize = 0;
        for (fb.cpoolSlice()) |value| {
            count += @intFromBool(value.tagOf() == core.value.Tag.function_bytecode);
        }
        return count;
    }

    pub fn dump(shape: Shape, path: []const u8, boundary: []const u8, snapshot: Snapshot) void {
        if (!dump_phase_ledgers) return;
        std.debug.print(
            "\nphase-ledgers shape={s} path={s} boundary={s}\n" ++
                "  ATOM    created={d} transferred={d} escaped={d} released={d} outstanding={d}\n" ++
                "  RELOC   created={d} bound={d} resolved={d} discarded={d} outstanding={d} pending={d}\n" ++
                "  BUILDER allocated={d} owned={d} committed={d} released={d}\n" ++
                "  SOURCE  created={d} attached={d} committed={d} discarded={d} outstanding={d}\n",
            .{
                shape.name,
                path,
                boundary,
                snapshot.atom.created,
                snapshot.atom.transferred,
                snapshot.atom.escaped,
                snapshot.atom.released,
                snapshot.atom.outstanding,
                snapshot.reloc.created,
                snapshot.reloc.bound,
                snapshot.reloc.resolved,
                snapshot.reloc.discarded,
                snapshot.reloc.outstanding,
                snapshot.reloc.pending_fixups,
                snapshot.builder.allocated,
                snapshot.builder.owned,
                snapshot.builder.committed,
                snapshot.builder.released,
                snapshot.source.created,
                snapshot.source.attached,
                snapshot.source.committed,
                snapshot.source.discarded,
                snapshot.source.outstanding,
            },
        );
    }
};

test "four-ledger phase-boundary ownership accounting parse-only" {
    for (&phase_ownership.shapes) |*shape| {
        const rt = try core.JSRuntime.create(std.testing.allocator, .{});
        defer rt.destroy();

        try phase_ownership.warmRuntime(rt, shape);

        var window: phase_ownership.Window = undefined;
        try window.init(rt, shape);
        defer window.deinit();

        var b1 = try window.sampleB1();
        var before_discard = try window.sample(.phase1);
        try std.testing.expect(std.meta.eql(b1, before_discard));

        // Parsing publishes no FunctionBytecode in any mode: the only producer
        // is pipeline.finalize.createFunctionBytecode. A tier-2 nested function
        // is a child FunctionDef here, and the census descends into child_list,
        // so the parse-only residual is zero for both tiers.
        try std.testing.expectEqual(
            @as(usize, 0),
            phase_ownership.publishedFunctionBytecodeCount(&window),
        );
        switch (shape.tier) {
            .exact_leaf => try std.testing.expectEqual(@as(usize, 0), window.state.function_def.child_list.len),
            .nested_function_bytecode => try std.testing.expect(window.state.function_def.child_list.len > 0),
        }

        try phase_ownership.expectB1(b1);

        window.discardTemporaries();
        var b4 = try window.sample(.phase1);
        const committed = b4.builder.owned;
        phase_ownership.setBuilderCommitted(&b1, committed);
        phase_ownership.setBuilderCommitted(&before_discard, committed);
        phase_ownership.setBuilderCommitted(&b4, committed);

        try std.testing.expect(std.meta.eql(b1, before_discard));
        try phase_ownership.expectCommon(b1);
        try phase_ownership.expectCommon(b4);
        try std.testing.expectEqual(b4.builder.owned, b4.builder.committed);
        try std.testing.expect(b4.builder.owned <= before_discard.builder.owned);
        // The parser's relocations and source markers are owned by the compact
        // Builder, which is a TEMPORARY: discarding temporaries discards them
        // whole. Nothing may survive into the artifact, because parsing alone
        // publishes no artifact.
        try std.testing.expectEqual(@as(usize, 0), b4.reloc.outstanding);
        try std.testing.expectEqual(b1.reloc.created, b4.reloc.discarded);
        try std.testing.expectEqual(@as(usize, 0), b4.source.outstanding);
        try std.testing.expectEqual(b1.source.created, b4.source.discarded);
        try std.testing.expectEqual(@as(usize, 0), b4.source.committed);

        phase_ownership.dump(shape.*, "parse-only", "B1-after-parse", b1);
        phase_ownership.dump(shape.*, "parse-only", "B1-before-discard", before_discard);
        phase_ownership.dump(shape.*, "parse-only", "B4-artifact-only", b4);

        window.releaseArtifact();
        var terminal = try window.sample(.phase1);
        phase_ownership.setBuilderCommitted(&terminal, 0);
        try phase_ownership.expectTerminal(terminal);
        phase_ownership.dump(shape.*, "parse-only", "terminal", terminal);
    }
}

test "typescript optional destructuring parameter keeps its default" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const sources = [_][]const u8{
        "const d = { a: 1 }; const f = ({ a }?: T = d) => a;",
        "const d = { a: 1 }; function g({ a }?: T = d) { return a; }",
        "const d = [1]; const f = ([a]?: T = d) => a;",
    };
    for (sources) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "optional-pattern.ts" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
    }
}

test "typescript optional marker after a declaration pattern is rejected" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const rejected = [_][]const u8{
        "const d = { a: 1 }; const { a }?: T = d;",
        "const d = { a: 1 }; let { a }?: T = d;",
        "const d = { a: 1 }; var { a }?: T = d;",
        "const d = [1]; const [a]?: T = d;",
        "const d = { a: 1 }; const { a }? = d;",
        "const d = { a: 1 }; for (const { a }? of [d]) {}",
        "const d = [1]; for (let [a]? of [d]) {}",
        "try {} catch ({ a }?) {}",
        "try {} catch ([a]?) {}",
        "try {} catch ({ a }?: T) {}",
        "function f() { using { a }?: T = null; }",
    };
    for (rejected) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "optional-pattern.ts" });
        defer parsed.deinit();
        const syntax_error = parsed.syntax_error orelse return error.TestUnexpectedResult;
        const expected: []const u8 = if (std.mem.indexOf(u8, source, "using ") != null)
            "expected ';', got '{'"
        else
            "'?' is not allowed here";
        try std.testing.expectEqualStrings(expected, syntax_error.message);
    }

    const accepted = [_][]const u8{
        "const d = { a: 1 }; const f = ({ a }?: T = d) => a;",
        "const d = { a: 1 }; function g({ a }?: T = d) { return a; }",
        "const d = [1]; const f = ([a]?: T = d) => a;",
        "const d = { a: 1 }; const { a }: T = d;",
        "try {} catch ({ a }: T) {}",
        "function g({ a }?: T) { return a; }",
    };
    for (accepted) |source| {
        var parsed = try compileForTest(rt, source, .{ .mode = .script, .filename = "optional-pattern.ts" });
        defer parsed.deinit();
        try std.testing.expect(parsed.syntax_error == null);
    }
}
