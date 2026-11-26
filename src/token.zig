//! Lexer tokens: the token kinds, their per-kind payloads, and the mapping
//! from keyword kinds to predefined atoms.

const std = @import("std");
const atom = @import("core/atom.zig");

/// Token kinds. A single-byte punctuator is its own ASCII byte, so the lexer
/// can `@fromBackingInt` it directly; every other kind is numbered from 0x80 up.
/// The keywords `kw_null..kw_await` are contiguous and follow the predefined
/// atom table's keyword block row for row (see `keywordAtom`).
pub const Kind = enum(u8) {
    number = 0x80,
    string,
    template,
    ident,
    regexp,
    mul_assign,
    div_assign,
    mod_assign,
    plus_assign,
    minus_assign,
    shl_assign,
    sar_assign,
    shr_assign,
    and_assign,
    xor_assign,
    or_assign,
    pow_assign,
    land_assign,
    lor_assign,
    double_question_mark_assign,
    dec,
    inc,
    shl,
    sar,
    shr,
    lte,
    gte,
    eq,
    strict_eq,
    neq,
    strict_neq,
    land,
    lor,
    pow,
    arrow,
    ellipsis,
    double_question_mark,
    question_mark_dot,
    err,
    private_name,
    eof,
    kw_null,
    kw_false,
    kw_true,
    kw_if,
    kw_else,
    kw_return,
    kw_var,
    kw_this,
    kw_delete,
    kw_void,
    kw_typeof,
    kw_new,
    kw_in,
    kw_instanceof,
    kw_do,
    kw_while,
    kw_for,
    kw_break,
    kw_continue,
    kw_switch,
    kw_case,
    kw_default,
    kw_throw,
    kw_try,
    kw_catch,
    kw_finally,
    kw_function,
    kw_debugger,
    kw_with,
    kw_class,
    kw_const,
    kw_enum,
    kw_export,
    kw_extends,
    kw_import,
    kw_super,
    kw_implements,
    kw_interface,
    kw_let,
    kw_package,
    kw_private,
    kw_protected,
    kw_public,
    kw_static,
    kw_yield,
    kw_await,
    /// Never lexed: `of` stays an `ident`. Parser lookahead uses this kind
    /// for the contextual keyword.
    kw_of,
    // Single-byte punctuators. `newline` is the balanced scan's
    // line-terminator sentinel.
    newline = '\n',
    bang = '!',
    percent = '%',
    amp = '&',
    lparen = '(',
    rparen = ')',
    star = '*',
    plus = '+',
    comma = ',',
    minus = '-',
    dot = '.',
    slash = '/',
    colon = ':',
    semicolon = ';',
    lt = '<',
    assign = '=',
    gt = '>',
    question = '?',
    lbracket = '[',
    rbracket = ']',
    caret = '^',
    lbrace = '{',
    pipe = '|',
    rbrace = '}',
    tilde = '~',

    const first_keyword: Kind = .kw_null;
    const last_keyword: Kind = .kw_await;

    pub fn isKeyword(kind: Kind) bool {
        const raw = @backingInt(kind);
        return raw >= @backingInt(first_keyword) and raw <= @backingInt(last_keyword);
    }

    /// The source byte of a single-byte punctuator, or null for every other
    /// kind.
    pub fn punctuatorByte(kind: Kind) ?u8 {
        const raw = @backingInt(kind);
        return if (raw < 0x80) raw else null;
    }

    /// The predefined atom naming a keyword kind.
    pub fn keywordAtom(kind: Kind) atom.Atom {
        std.debug.assert(kind.isKeyword());
        return atom.Atom.fromRaw(atom.ids.null_.raw() + @backingInt(kind) - @backingInt(first_keyword));
    }

    /// A short chain of keyword kinds for each (length, initial letter).
    /// The spelling itself already lives in the predefined atom table.
    const KeywordBuckets = struct {
        heads: [11][26]Kind,
        next: [@backingInt(last_keyword) + 1 - @backingInt(first_keyword)]Kind,
    };
    const keyword_buckets: KeywordBuckets = blk: {
        @setEvalBranchQuota(10_000);
        const first = @backingInt(first_keyword);
        const end = @backingInt(last_keyword) + 1;
        var buckets = KeywordBuckets{ .heads = @splat(@splat(.ident)), .next = undefined };
        for (first..end) |raw| {
            const kind: Kind = @fromBackingInt(@intCast(raw));
            const word = keywordSpelling(kind);
            const head = &buckets.heads[word.len][word[0] - 'a'];
            buckets.next[raw - first] = head.*;
            head.* = kind;
        }
        break :blk buckets;
    };

    fn keywordSpelling(comptime kind: Kind) []const u8 {
        return @tagName(kind)["kw_".len..];
    }

    /// The keyword kind spelled by `lexeme`, if any.
    pub fn keyword(lexeme: []const u8) ?Kind {
        if (lexeme.len < 2 or lexeme.len >= keyword_buckets.heads.len) return null;
        const initial = lexeme[0] -% 'a';
        if (initial >= 26) return null;
        var kind = keyword_buckets.heads[lexeme.len][initial];
        while (kind != .ident) {
            if (std.mem.eql(u8, lexeme, atom.predefinedName(kind.keywordAtom()))) return kind;
            kind = keyword_buckets.next[@backingInt(kind) - @backingInt(first_keyword)];
        }
        return null;
    }

    comptime {
        // `keywordAtom` is plain arithmetic, so a reordering on either side
        // must fail the build instead of misnaming keywords.
        @setEvalBranchQuota(10_000);
        std.debug.assert(atom.last_keyword == keywordAtom(last_keyword));
        for (@backingInt(first_keyword)..@backingInt(last_keyword) + 1) |raw| {
            const kind: Kind = @fromBackingInt(@intCast(raw));
            std.debug.assert(std.mem.eql(u8, atom.predefinedName(keywordAtom(kind)), keywordSpelling(kind)));
        }
    }
};

test "keyword buckets match complete spellings and reject lookalikes" {
    for ([_][]const u8{ "coast", "cAsse", "pRivate", "Class", "of", "", "a", "\xffstat", "constructor" }) |word| {
        try std.testing.expectEqual(@as(?Kind, null), Kind.keyword(word));
    }
    for (@backingInt(Kind.first_keyword)..@backingInt(Kind.last_keyword) + 1) |id| {
        const kind: Kind = @fromBackingInt(@intCast(id));
        try std.testing.expectEqual(@as(?Kind, kind), Kind.keyword(atom.predefinedName(kind.keywordAtom())));
    }
}

/// Whether `/` or `/=` after `prev` starts a regular expression literal.
/// `null` is the start of input. `.kw_of` is intentionally absent: the lexer
/// keeps `of` as `.ident`, so `for (x of /re/)` and `of / g` are the same
/// kind until a caller has classified the contextual keyword.
pub fn slashAfterStartsRegexp(prev: ?Kind) bool {
    const previous = prev orelse return true;
    return switch (previous) {
        .lparen,
        .lbracket,
        .lbrace,
        .comma,
        .semicolon,
        .colon,
        .question,
        .assign,
        .bang,
        .tilde,
        .plus,
        .minus,
        .star,
        .percent,
        .amp,
        .pipe,
        .caret,
        .arrow,
        .lte,
        .gte,
        .eq,
        .strict_eq,
        .neq,
        .strict_neq,
        .shl,
        .sar,
        .shr,
        .land,
        .lor,
        .pow,
        .double_question_mark,
        .question_mark_dot,
        .mul_assign,
        .div_assign,
        .mod_assign,
        .plus_assign,
        .minus_assign,
        .shl_assign,
        .sar_assign,
        .shr_assign,
        .and_assign,
        .xor_assign,
        .or_assign,
        .pow_assign,
        .land_assign,
        .lor_assign,
        .double_question_mark_assign,
        .kw_return,
        .kw_case,
        .kw_throw,
        .kw_delete,
        .kw_void,
        .kw_typeof,
        .kw_new,
        .kw_in,
        .kw_instanceof,
        .kw_do,
        .kw_else,
        .kw_yield,
        .kw_await,
        => true,
        else => false,
    };
}

pub const TemplatePart = enum(u8) {
    no_substitution, // `...`
    head, // `... ${
    middle, // }... ${
    tail, // }...`
};

/// Per-kind token payload.
pub const Payload = union(enum) {
    none,
    /// `number`; a BigInt literal keeps its digits in `bigint_text`.
    num: struct {
        value: f64,
        is_bigint: bool = false,
        bigint_text: []const u8 = "",
    },
    /// `string` / `template`. `sep` is the opening delimiter (`'`, `"`, or
    /// `` ` ``).
    str: struct {
        bytes: []const u8,
        raw_bytes: []const u8 = &.{},
        cooked_invalid: bool = false,
        contains_escape: bool = false,
        contains_legacy_escape: bool = false,
        sep: u8,
        template: ?TemplatePart = null,
    },
    /// `ident`, `private_name`, and every keyword.
    ident: struct {
        atom: atom.Atom,
        has_escape: bool,
    },
    /// `regexp` — pattern and flags as source slices.
    regexp: struct {
        pattern: []const u8,
        flags: []const u8,
    },
};

/// String and template text borrows the source when unchanged. The token owns
/// decoded or normalized buffers. Use Lexer.dupToken and Lexer.freeToken for
/// copies and cleanup. RegExp patterns and flags borrow the source.
pub const Token = struct {
    kind: Kind,
    line_num: u32,
    col_num: u32,
    /// Byte range `start..end` of the token in the source buffer.
    start: usize,
    end: usize,
    payload: Payload,

    pub fn len(tok: *const Token) usize {
        return tok.end - tok.start;
    }
};
