//! QuickJS-aligned lexer.
//!
//! Mirrors `next_token`, `js_parse_string`, `js_parse_template_part`,
//! `js_parse_regexp`, and the helpers around them in
//! QuickJS `quickjs.c`.
//!
const std = @import("std");
const ByteList = @import("core/byte_list.zig").ByteList;
const atom_module = @import("core/atom.zig");
const simple_token = @import("simple_token.zig");
const unicode = @import("libs/unicode.zig");
const number_format = @import("libs/number_format.zig");
const t = @import("token.zig");

const AtomTable = atom_module.AtomTable;

pub const Error = error{
    UnexpectedEof,
    UnterminatedString,
    UnterminatedTemplate,
    UnterminatedRegExp,
    UnterminatedComment,
    InvalidEscape,
    InvalidUnicodeEscape,
    InvalidUtf8,
    InvalidNumber,
    InvalidIdentifier,
    InvalidPrivateName,
    InvalidRegExp,
    LegacyOctalInStrictMode,
    HtmlCommentInModule,
    OutOfMemory,
    SyntaxError,
};

pub const Lexer = struct {
    /// Allocator for token text that needs decoding or normalization.
    /// Call freeToken to release any buffers owned by a token.
    allocator: std.mem.Allocator,
    atoms: *AtomTable,

    source: []const u8,
    /// Current byte offset.
    pos: usize = 0,
    /// 1-based line/column of the byte at `pos`.
    line: u32 = 1,
    col: u32 = 1,

    /// Parser flags that influence lexing (mirror `JSParseState` fields).
    is_strict_mode: bool = false,
    is_module: bool = false,
    allow_html_comments: bool = true,
    /// Set whenever a LineTerminator (or the equivalent) was skipped
    /// before the most recently emitted token. Mirrors
    /// `JSParseState.got_lf`.
    got_lf: bool = false,
    /// Set by a token-level pre-scan that never uses identifier atoms (see
    /// `emitIdentifierOrKeyword`). The real parse always runs with it clear.
    skim_identifiers: bool = false,

    /// Snapshot taken at the start of the most recent token (so that
    /// the parser can build a `Token` with `ptr`, `line_num`, and
    /// `col_num` matching QuickJS).
    mark_pos: usize = 0,
    mark_line: u32 = 1,
    mark_col: u32 = 1,

    /// Recently interned ASCII identifiers of this source, by spelling hash.
    /// A source names the same few identifiers over and over; a hit skips the
    /// atom table's bucket walk, whose entries are cold in a large table. Only
    /// spellings that are slices of `source` are kept (the compare reads them
    /// again), and the atoms stay live: interning noted each one in the
    /// compilation's atom scope, which outlives this lexer.
    /// Cleared on first use, and only for a source long enough to repeat
    /// itself: a `new Function` body would pay more to clear it than it saves.
    ident_cache: [ident_cache_slots]IdentCacheSlot = undefined,
    ident_cache_state: enum { unused, ready, off } = .unused,

    const ident_cache_slots = 256;
    const ident_cache_min_source = 4096;
    const IdentCacheSlot = struct {
        hash: u32 = 0,
        len: u32 = 0,
        ptr: [*]const u8 = undefined,
        atom: atom_module.Atom = atom_module.null_atom,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        atoms: *AtomTable,
        source: []const u8,
    ) Lexer {
        return .{
            .allocator = allocator,
            .atoms = atoms,
            .source = source,
        };
    }

    pub fn deinit(self: *Lexer) void {
        _ = self;
    }

    /// TypeScript generic closers. The parser asks for one `>` while the
    /// current token is `>>`, `>>>`, `>=`, `>>=`, or `>>>=`: re-cut the
    /// token to the single leading `>` and park the cursor right after
    /// it, so the remaining bytes are lexed again as their own token.
    /// Mirrors the TypeScript scanner's `reScanGreaterToken`.
    pub fn splitGreaterThan(self: *Lexer, tok: *t.Token) void {
        std.debug.assert(tok.len() >= 2 and self.source[tok.start] == '>');
        self.splitLeadingByte(tok, '>');
    }

    /// Same re-cut for `<<` and `<<=` when a type argument list or type
    /// parameter list starts with the first `<` (`f<<T>() => T>(x)`).
    pub fn splitLessThan(self: *Lexer, tok: *t.Token) void {
        std.debug.assert(tok.len() >= 2 and self.source[tok.start] == '<');
        self.splitLeadingByte(tok, '<');
    }

    fn splitLeadingByte(self: *Lexer, tok: *t.Token, byte: u8) void {
        self.pos = tok.start + 1;
        self.line = tok.line_num;
        self.col = tok.col_num + 1;
        tok.kind = @fromBackingInt(@intCast(byte));
        tok.end = self.pos;
        tok.payload = .none;
    }

    inline fn releaseTokenPayload(self: *Lexer, tok: *t.Token) void {
        // qjs free_token releases every identifier/private-name atom
        // here. TGC S3-c: the token's id is an ordinary borrow now -- the
        // compile scope roots it and the sweep retires it, so only a string
        // payload owns anything.
        if (tok.payload == .str) self.releaseStringPayload(tok.payload.str);
    }

    noinline fn releaseStringPayload(self: *Lexer, s: @FieldType(t.Payload, "str")) void {
        if (s.bytes.len > 0 and !self.isSourceSlice(s.bytes)) self.allocator.free(s.bytes);
        if (s.raw_bytes.len > 0 and !self.isSourceSlice(s.raw_bytes)) self.allocator.free(s.raw_bytes);
    }

    pub fn freeToken(self: *Lexer, tok: *t.Token) void {
        self.releaseTokenPayload(tok);
        tok.payload = .none;
    }

    /// QuickJS `next_token` releases the current JSToken and overwrites it
    /// in one operation. Keep the same hot-path lifetime here: clearing a
    /// tagged union writes its full backing storage, which is unnecessary
    /// immediately before `nextInto` replaces every field. On lexer error
    /// the old payload has already been released, so invalidate it before
    /// returning to keep State.deinit safe.
    pub fn nextIntoReplacing(self: *Lexer, out: *t.Token) Error!void {
        self.releaseTokenPayload(out);
        self.nextInto(out) catch |err| {
            out.payload = .none;
            return err;
        };
    }

    /// Retain every owned token payload for a speculative parser snapshot.
    /// The returned token is an independent owner and must eventually be
    /// passed to `freeToken` or transferred back into parser state.
    pub fn dupToken(self: *Lexer, tok: t.Token) Error!t.Token {
        var copy = tok;
        switch (tok.payload) {
            .ident => |ident| {
                var retained = ident;
                retained.atom = ident.atom;
                copy.payload = .{ .ident = retained };
            },
            .str => |str| {
                var retained = str;
                const owns_bytes = str.bytes.len > 0 and !self.isSourceSlice(str.bytes);
                const owns_raw = str.raw_bytes.len > 0 and !self.isSourceSlice(str.raw_bytes);
                if (owns_bytes) retained.bytes = try self.allocator.dupe(u8, str.bytes);
                errdefer if (owns_bytes) self.allocator.free(retained.bytes);
                if (owns_raw) retained.raw_bytes = try self.allocator.dupe(u8, str.raw_bytes);
                copy.payload = .{ .str = retained };
            },
            else => {},
        }
        return copy;
    }

    fn isSourceSlice(self: *const Lexer, bytes: []const u8) bool {
        if (bytes.len == 0) return true;
        const source_start = @intFromPtr(self.source.ptr);
        const source_end = source_start + self.source.len;
        const bytes_start = @intFromPtr(bytes.ptr);
        const bytes_end = bytes_start + bytes.len;
        return bytes_start >= source_start and bytes_end <= source_end;
    }

    /// Return whether a line terminator was seen before the most recent token.
    pub fn gotLineTerminator(self: *Lexer) bool {
        return self.got_lf;
    }

    /// Produce the next token. Returns `.eof` at end of input.
    pub fn next(self: *Lexer) Error!t.Token {
        var result: t.Token = undefined;
        try self.nextInto(&result);
        return result;
    }

    /// QuickJS's `next_token` writes the next `JSToken` directly into the
    /// parse state. Hot speculative scans provide the final storage so a
    /// large Token is not copied out of an error-union return buffer.
    pub fn nextInto(self: *Lexer, out: *t.Token) Error!void {
        try self.skipTrivia();
        self.mark();

        if (self.pos >= self.source.len) {
            self.emitPunct(out, .eof);
            return;
        }

        const c = self.peek();

        if (isAsciiIdentStart(c) or c >= 0x80 or self.startsUnicodeEscape()) {
            return self.lexIdentifier(out);
        }
        if (isDecimalDigit(c)) {
            return self.lexNumber(out, false);
        }
        if (c == '#') {
            return self.lexPrivateName(out);
        }
        if (c == '"' or c == '\'') {
            return self.lexString(out, c);
        }
        if (c == '`') {
            return self.lexTemplate(out, .head_or_no_subst);
        }
        if (c == '.') {
            return self.lexDotOrNumber(out);
        }
        return self.lexPunctuator(out);
    }

    /// Resume lexing a template after the parser closed a `${ ... }`
    /// substitution. Mirrors the second call into
    /// `js_parse_template_part`.
    ///
    /// **Lexer position contract**: must be called with `pos` AT the
    /// closing `}` byte. The `nextTemplatePartAfterBraceInto` variant is
    /// for the parser case where the `}` has already been advanced past
    /// (i.e. the parser observed `}` as the lookahead token after the
    /// substitution's expression, so `lex.pos` is one byte past `}`).
    pub fn nextTemplatePart(self: *Lexer) Error!t.Token {
        var result: t.Token = undefined;
        try self.nextTemplatePartInto(&result);
        return result;
    }

    pub fn nextTemplatePartInto(self: *Lexer, out: *t.Token) Error!void {
        self.mark();
        return self.lexTemplate(out, .middle_or_tail);
    }

    /// Like `nextTemplatePartInto`, but assumes the closing `}` has already
    /// been lexed and consumed by the parser's lookahead. Used by the
    /// expression parser, which discovers `}` only via its standard
    /// post-expression lookahead.
    pub fn nextTemplatePartAfterBraceInto(self: *Lexer, out: *t.Token) Error!void {
        self.mark();
        return self.lexTemplateBody(out, .middle_or_tail, false);
    }

    /// Re-lex the most recently emitted `/` or `/=` as a regexp literal.
    /// `mark_pos` is that slash; `mark_line` and `mark_col` were recorded
    /// with it.
    pub fn rescanRegexp(self: *Lexer) Error!t.Token {
        var result: t.Token = undefined;
        try self.rescanLastSlashAsRegexpInto(&result);
        return result;
    }

    pub fn rescanLastSlashAsRegexpInto(self: *Lexer, out: *t.Token) Error!void {
        const slash_offset = self.mark_pos;
        std.debug.assert(slash_offset < self.source.len and self.source[slash_offset] == '/');
        const next_byte = if (slash_offset + 1 < self.source.len) self.source[slash_offset + 1] else 0;
        std.debug.assert(next_byte == '=' or (next_byte != '/' and next_byte != '*'));
        self.pos = slash_offset;
        self.line = self.mark_line;
        self.col = self.mark_col;
        self.mark();
        return self.lexRegexp(out);
    }

    // ---- internals ---------------------------------------------------

    inline fn peek(self: *const Lexer) u8 {
        return self.source[self.pos];
    }

    inline fn peekAt(self: *const Lexer, n: usize) u8 {
        return if (self.pos + n < self.source.len) self.source[self.pos + n] else 0;
    }

    inline fn remaining(self: *const Lexer) usize {
        return self.source.len - self.pos;
    }

    /// QuickJS `peek_token(..., TRUE)` equivalent for the identifier-arrow
    /// test. It is non-owning and does not mutate lexer state. Inputs that
    /// need the full lexer error path return `null` so the caller falls
    /// back to ordinary tokenization.
    pub fn simpleNextIsArrowNoLineTerminator(self: *const Lexer) ?bool {
        var pos = self.pos;
        return switch (simple_token.next(self.source, &pos, true)) {
            .arrow => true,
            .unsupported => null,
            else => false,
        };
    }

    /// Non-owning fast path for the common parenthesized-expression case.
    /// The helper returns null whenever raw bytes are not sufficient to
    /// distinguish structure, preserving the full lexer as the oracle.
    pub fn simpleCurrentParenIsArrowHead(self: *const Lexer) ?bool {
        return simple_token.parenArrowAfterOpen(self.source, self.pos);
    }

    /// Advance one byte. Lines end at LF, lone CR, the LF of CRLF, or a raw
    /// U+2028/U+2029 (LineTerminatorSequence; strings and templates may hold
    /// them raw); columns count code points, so UTF-8 continuation bytes do
    /// not advance them.
    inline fn bump(self: *Lexer) void {
        const b = self.source[self.pos];
        self.pos += 1;
        if (b == '\n' or (b == '\r' and (self.pos >= self.source.len or self.source[self.pos] != '\n')) or
            (b == 0xE2 and self.pos + 1 < self.source.len and self.source[self.pos] == 0x80 and
                (self.source[self.pos + 1] == 0xA8 or self.source[self.pos + 1] == 0xA9)))
        {
            self.line += 1;
            self.col = 1;
        } else if (b & 0xC0 != 0x80) {
            self.col += 1;
        }
    }

    fn mark(self: *Lexer) void {
        self.mark_pos = self.pos;
        self.mark_line = self.line;
        self.mark_col = self.col;
    }

    inline fn emitInto(self: *Lexer, out: *t.Token, kind: t.Kind, payload: t.Payload) void {
        out.* = .{
            .kind = kind,
            .line_num = self.mark_line,
            .col_num = self.mark_col,
            .start = self.mark_pos,
            .end = self.pos,
            .payload = payload,
        };
    }

    inline fn eat(self: *Lexer, c: u8) bool {
        if (self.pos < self.source.len and self.peek() == c) {
            self.bump();
            return true;
        }
        return false;
    }

    inline fn emitPunct(self: *Lexer, out: *t.Token, kind: t.Kind) void {
        self.emitInto(out, kind, .{ .none = {} });
    }

    fn skipTrivia(self: *Lexer) Error!void {
        self.got_lf = false;
        var allow_html_close = self.col == 1;
        while (self.pos < self.source.len) {
            const c = self.peek();
            if (c == ' ' or c == '\t' or c == 0x0B or c == 0x0C) {
                var end = self.pos + 1;
                while (end < self.source.len and self.source[end] == c) end += 1;
                self.col += @intCast(end - self.pos);
                self.pos = end;
                continue;
            }
            if (c >= 0x80) {
                if (self.skipNonAsciiWhiteSpace()) |is_line_terminator| {
                    if (is_line_terminator) {
                        self.got_lf = true;
                        allow_html_close = true;
                    }
                    continue;
                }
            }
            if (c == '\n' or c == '\r') {
                self.got_lf = true;
                allow_html_close = true;
                self.bump();
                continue;
            }
            if (c == '/') {
                if (self.peekAt(1) == '/') {
                    try self.skipLineComment();
                    continue;
                }
                if (self.peekAt(1) == '*') {
                    const had_newline = try self.skipBlockComment();
                    if (had_newline) {
                        self.got_lf = true;
                        allow_html_close = true;
                    }
                    continue;
                }
            }
            // HTML-like comments are spec-permitted only in script mode
            // (B.1.3). They begin with `<!--` anywhere, and `-->` only
            // after a LineTerminator (or BOM/start of file).
            if (c == '<' and self.allow_html_comments and !self.is_module and self.startsWithBytes("<!--")) {
                try self.skipLineComment();
                continue;
            }
            if (c == '-' and self.allow_html_comments and !self.is_module and allow_html_close and self.startsWithBytes("-->")) {
                try self.skipLineComment();
                continue;
            }
            // Hashbang only at start of file.
            if (self.pos == 0 and self.startsWithBytes("#!")) {
                try self.skipLineComment();
                allow_html_close = true;
                continue;
            }
            return;
        }
    }

    fn skipLineComment(self: *Lexer) Error!void {
        while (self.pos < self.source.len) {
            self.skipCommentAscii(false);
            if (self.pos == self.source.len) return;
            const c = self.peek();
            if (c == '\n' or c == '\r') return;
            if (nonAsciiLineTerminator(self.source[self.pos..]) != null) return;
            self.bump();
        }
    }

    /// Consume an ASCII run with no line break or possible comment delimiter.
    /// Leave UTF-8 and line accounting to bump at the boundary.
    inline fn skipCommentAscii(self: *Lexer, comptime block: bool) void {
        var end = self.pos;
        // Keep the last byte for the block scanner's unterminated-comment
        // diagnostic when there is no room left for a closing delimiter.
        const limit = self.source.len - @intFromBool(block);
        while (end < limit) : (end += 1) {
            const c = self.source[end];
            if (c >= 0x80 or c == '\n' or c == '\r' or (block and c == '*')) break;
        }
        self.col += @intCast(end - self.pos);
        self.pos = end;
    }

    fn skipNonAsciiWhiteSpace(self: *Lexer) ?bool {
        const space = nonAsciiWhiteSpace(self.source[self.pos..]) orelse return null;
        self.pos += space.len;
        if (space.line_terminator) {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        return space.line_terminator;
    }

    fn skipBlockComment(self: *Lexer) Error!bool {
        self.bump(); // /
        self.bump(); // *
        var saw_newline = false;
        while (self.pos + 1 < self.source.len) {
            self.skipCommentAscii(true);
            if (self.pos + 1 >= self.source.len) break;
            if (self.peek() == '*' and self.peekAt(1) == '/') {
                self.bump();
                self.bump();
                return saw_newline;
            }
            if (nonAsciiLineTerminator(self.source[self.pos..])) |len| {
                saw_newline = true;
                self.pos += len;
                self.line += 1;
                self.col = 1;
                continue;
            }
            const c = self.peek();
            if (c == '\n' or c == '\r') saw_newline = true;
            self.bump();
        }
        return error.UnterminatedComment;
    }

    fn startsWithBytes(self: *const Lexer, lit: []const u8) bool {
        if (self.remaining() < lit.len) return false;
        return std.mem.eql(u8, self.source[self.pos..][0..lit.len], lit);
    }

    fn startsUnicodeEscape(self: *const Lexer) bool {
        return self.remaining() >= 2 and self.peek() == '\\' and self.peekAt(1) == 'u';
    }

    // ---- identifiers / keywords --------------------------------------

    fn lexIdentifier(self: *Lexer, out: *t.Token) Error!void {
        if (try self.lexAsciiIdentifierNoEscape(out)) return;

        var has_escape = false;
        // Scratch buffer for the decoded identifier (used for keyword
        // lookup and atom interning when escapes are present).
        var decoded = ByteList.empty;
        defer decoded.deinit(self.allocator);

        // First code point.
        if (self.peek() == '\\') {
            const cp = try self.consumeUnicodeEscape();
            if (!unicode.isIdentifierStart(cp)) return error.InvalidIdentifier;
            try appendUtf8(&decoded, self.allocator, cp);
            has_escape = true;
        } else {
            try self.consumeIdentCodePoint(&decoded, true);
        }

        while (self.pos < self.source.len) {
            const c = self.peek();
            if (c == '\\') {
                if (!self.startsUnicodeEscape()) break;
                const cp = try self.consumeUnicodeEscape();
                if (!unicode.isIdentifierContinue(cp)) return error.InvalidIdentifier;
                try appendUtf8(&decoded, self.allocator, cp);
                has_escape = true;
                continue;
            }
            if (isAsciiIdentContinue(c)) {
                try decoded.append(self.allocator, c);
                self.bump();
                continue;
            }
            if (nonAsciiWhiteSpace(self.source[self.pos..]) != null) break;
            if (c >= 0x80) {
                try self.consumeIdentCodePoint(&decoded, false);
                continue;
            }
            break;
        }

        const lexeme = decoded.items;
        try self.emitIdentifierOrKeyword(out, lexeme, has_escape);
    }

    fn lexAsciiIdentifierNoEscape(self: *Lexer, out: *t.Token) Error!bool {
        if (self.peek() == '\\' or self.peek() >= 0x80) return false;

        const start = self.pos;
        // The atom table's spelling hash, folded into this walk.
        var hash = AtomTable.asciiIdentifierHashStep(0, self.peek());
        var end = start + 1;
        while (end < self.source.len) : (end += 1) {
            const c = self.source[end];
            if (!isAsciiIdentContinue(c)) {
                if (c == '\\' or c >= 0x80) return false;
                break;
            }
            hash = AtomTable.asciiIdentifierHashStep(hash, c);
        }
        // Each ASCII identifier byte occupies one column. Leave the cursor
        // at the start until the whole spelling is known to follow this path.
        const lexeme = self.source[start..end];
        self.pos = end;
        self.col += @intCast(lexeme.len);
        try self.emitIdentifierOrKeywordHashed(out, lexeme, false, hash);
        return true;
    }

    fn emitIdentifierOrKeyword(self: *Lexer, out: *t.Token, lexeme: []const u8, has_escape: bool) Error!void {
        return self.emitIdentifierOrKeywordHashed(out, lexeme, has_escape, null);
    }

    /// `ascii_hash`: the atom spelling hash of an unescaped ASCII lexeme,
    /// computed while it was scanned.
    inline fn emitIdentifierOrKeywordHashed(self: *Lexer, out: *t.Token, lexeme: []const u8, has_escape: bool, ascii_hash: ?u32) Error!void {
        // Keywords resolve by spelling before the general atom table: their
        // atoms are predefined, so no hash lookup is needed.
        if (!has_escape) {
            if (t.Kind.keyword(lexeme)) |kind| {
                self.emitInto(out, kind, .{ .ident = .{ .atom = kind.keywordAtom(), .has_escape = false } });
                return;
            }
        }

        // A skimming pre-scan only tells identifiers apart from other token
        // kinds, apart from the few contextual words it tests by name. Every
        // other identifier keeps its token kind and gets no atom: hashing and
        // probing the atom table for each name of a class body, only to drop
        // the result, was most of what such a scan cost.
        if (self.skim_identifiers and !skimNeedsAtom(lexeme)) {
            self.emitInto(out, .ident, .{ .ident = .{ .atom = atom_module.null_atom, .has_escape = has_escape } });
            return;
        }
        const a = if (ascii_hash) |hash|
            try self.internAsciiIdentifierCached(lexeme, hash)
        else
            try self.atoms.internString(lexeme);
        self.emitInto(out, .ident, .{ .ident = .{ .atom = a, .has_escape = has_escape } });
    }

    fn internAsciiIdentifierCached(self: *Lexer, lexeme: []const u8, hash: u32) Error!atom_module.Atom {
        switch (self.ident_cache_state) {
            .ready => {},
            .off => return self.atoms.internAsciiIdentifier(lexeme, hash),
            .unused => {
                if (self.source.len < ident_cache_min_source) {
                    self.ident_cache_state = .off;
                    return self.atoms.internAsciiIdentifier(lexeme, hash);
                }
                @memset(&self.ident_cache, .{});
                self.ident_cache_state = .ready;
            },
        }
        const slot = &self.ident_cache[(hash ^ (hash >> 11)) & (ident_cache_slots - 1)];
        if (slot.hash == hash and slot.len == lexeme.len and std.mem.eql(u8, slot.ptr[0..slot.len], lexeme)) return slot.atom;
        const a = try self.atoms.internAsciiIdentifier(lexeme, hash);
        const source_start = @intFromPtr(self.source.ptr);
        const lexeme_start = @intFromPtr(lexeme.ptr);
        if (lexeme_start >= source_start and lexeme_start + lexeme.len <= source_start + self.source.len and lexeme.len <= std.math.maxInt(u32)) {
            slot.* = .{ .hash = hash, .len = @intCast(lexeme.len), .ptr = lexeme.ptr, .atom = a };
        }
        return a;
    }

    /// Contextual words a skimming scan compares by name.
    fn skimNeedsAtom(lexeme: []const u8) bool {
        return switch (lexeme.len) {
            2 => std.mem.eql(u8, lexeme, "of"),
            8 => std.mem.eql(u8, lexeme, "readonly") or std.mem.eql(u8, lexeme, "override"),
            11 => std.mem.eql(u8, lexeme, "constructor"),
            else => false,
        };
    }

    fn consumeIdentCodePoint(self: *Lexer, out: *ByteList, is_start: bool) Error!void {
        const start = self.pos;
        const c0 = self.peek();
        if (c0 < 0x80) {
            const ok = if (is_start) isAsciiIdentStart(c0) else isAsciiIdentContinue(c0);
            if (!ok) return error.InvalidIdentifier;
            self.bump();
            try out.append(self.allocator, c0);
            return;
        }
        const cp = try self.decodeUtf8();
        const ok = if (is_start) unicode.isIdentifierStart(cp) else unicode.isIdentifierContinue(cp);
        if (!ok) return error.InvalidIdentifier;
        try out.appendSlice(self.allocator, self.source[start..self.pos]);
    }

    fn lexPrivateName(self: *Lexer, out: *t.Token) Error!void {
        // Consume `#`. The atom keeps the leading `#` (matches QuickJS
        // representation: private name atoms start with `#`).
        self.bump();
        var decoded = ByteList.empty;
        defer decoded.deinit(self.allocator);
        try decoded.append(self.allocator, '#');
        var has_escape = false;

        if (self.pos >= self.source.len) return error.InvalidPrivateName;
        if (self.peek() == '\\') {
            const cp = try self.consumeUnicodeEscape();
            if (!unicode.isIdentifierStart(cp)) return error.InvalidPrivateName;
            try appendUtf8(&decoded, self.allocator, cp);
            has_escape = true;
        } else {
            try self.consumeIdentCodePoint(&decoded, true);
        }
        while (self.pos < self.source.len) {
            const c = self.peek();
            if (c == '\\') {
                if (!self.startsUnicodeEscape()) break;
                const cp = try self.consumeUnicodeEscape();
                if (!unicode.isIdentifierContinue(cp)) return error.InvalidPrivateName;
                try appendUtf8(&decoded, self.allocator, cp);
                has_escape = true;
                continue;
            }
            if (isAsciiIdentContinue(c)) {
                try decoded.append(self.allocator, c);
                self.bump();
                continue;
            }
            if (nonAsciiWhiteSpace(self.source[self.pos..]) != null) break;
            if (c >= 0x80) {
                try self.consumeIdentCodePoint(&decoded, false);
                continue;
            }
            break;
        }

        const a = try self.atoms.internString(decoded.items);
        self.emitInto(out, .private_name, .{ .ident = .{ .atom = a, .has_escape = has_escape } });
    }

    // ---- numbers -----------------------------------------------------

    fn lexDotOrNumber(self: *Lexer, out: *t.Token) Error!void {
        if (self.peekAt(1) == '.' and self.peekAt(2) == '.') {
            self.bump();
            self.bump();
            self.bump();
            self.emitPunct(out, .ellipsis);
            return;
        }
        if (isDecimalDigit(self.peekAt(1))) {
            return self.lexNumber(out, true);
        }
        self.bump();
        self.emitPunct(out, .dot);
    }

    fn lexNumber(self: *Lexer, out: *t.Token, leading_dot: bool) Error!void {
        const start = self.pos;
        var is_bigint = false;

        if (!leading_dot and self.peek() == '0' and self.remaining() >= 2) {
            const p = self.peekAt(1);
            switch (p) {
                'x', 'X' => {
                    self.bump();
                    self.bump();
                    if (!consumeHexDigits(self)) return error.InvalidNumber;
                    if (self.eat('n')) is_bigint = true;
                    return self.finishNumber(out, start, is_bigint, 16);
                },
                'o', 'O' => {
                    self.bump();
                    self.bump();
                    if (!consumeOctalDigits(self)) return error.InvalidNumber;
                    if (self.eat('n')) is_bigint = true;
                    return self.finishNumber(out, start, is_bigint, 8);
                },
                'b', 'B' => {
                    self.bump();
                    self.bump();
                    if (!consumeBinaryDigits(self)) return error.InvalidNumber;
                    if (self.eat('n')) is_bigint = true;
                    return self.finishNumber(out, start, is_bigint, 2);
                },
                else => {},
            }
        }

        if (!leading_dot) {
            try consumeDecDigitsRequired(self);
            // A LegacyOctalIntegerLiteral ends at its digits: `017.a` is a
            // member access, not a fraction.
            if (isLegacyOctalInteger(self.source[start..self.pos])) {
                return self.finishNumber(out, start, false, 10);
            }
        }
        if (self.eat('.')) {
            try consumeOptionalFractionDigits(self);
        } else if (leading_dot) {
            // .NNN form: bumps already done by caller, just consume more digits
            try consumeOptionalFractionDigits(self);
        }
        if (self.pos < self.source.len and (self.peek() == 'e' or self.peek() == 'E')) {
            self.bump();
            if (self.pos < self.source.len and (self.peek() == '+' or self.peek() == '-')) self.bump();
            if (!consumeDecDigits(self)) return error.InvalidNumber;
        } else if (self.eat('n')) {
            is_bigint = true;
        }
        return self.finishNumber(out, start, is_bigint, 10);
    }

    fn finishNumber(self: *Lexer, out: *t.Token, start: usize, is_bigint: bool, base: u8) Error!void {
        // Reject identifier characters immediately after a numeric literal
        // (e.g. `123abc` is a single error per spec, not two tokens).
        if (self.pos < self.source.len) {
            const nc = self.peek();
            if (isAsciiIdentContinue(nc) or (nc >= 0x80 and nonAsciiWhiteSpace(self.source[self.pos..]) == null)) {
                return error.InvalidNumber;
            }
        }
        const lexeme = self.source[start..self.pos];
        if (is_bigint) {
            if (base == 10 and decimalBigIntHasInvalidLeadingZero(lexeme)) return error.InvalidNumber;
            self.emitInto(out, .number, .{ .num = .{
                .value = 0,
                .is_bigint = true,
                .bigint_text = lexeme[0 .. lexeme.len - 1],
            } });
            return;
        }
        if (base == 10) {
            if (try legacyOrNonOctalDecimalValue(self, lexeme)) |value| {
                self.emitInto(out, .number, .{ .num = .{ .value = value } });
                return;
            }
        }
        const value = parseNumberLiteral(lexeme) orelse return error.InvalidNumber;
        self.emitInto(out, .number, .{ .num = .{ .value = value } });
    }

    // ---- strings -----------------------------------------------------

    fn lexString(self: *Lexer, out: *t.Token, quote: u8) Error!void {
        self.bump(); // opening quote
        const content_start = self.pos;
        while (self.pos < self.source.len) {
            const c = self.peek();
            if (c == quote) {
                const bytes = self.source[content_start..self.pos];
                if (!std.unicode.wtf8ValidateSlice(bytes)) return error.InvalidUtf8;
                self.bump();
                self.emitInto(out, .string, .{ .str = .{
                    .bytes = bytes,
                    .contains_escape = false,
                    .contains_legacy_escape = false,
                    .sep = quote,
                } });
                return;
            }
            if (c == '\n' or c == '\r') return error.UnterminatedString;
            if (c == '\\') break;
            self.bump();
        }
        if (self.pos >= self.source.len) return error.UnterminatedString;

        var buf = ByteList.empty;
        defer buf.deinit(self.allocator);
        var run_start = content_start;
        var contains_legacy_escape = false;

        while (self.pos < self.source.len) {
            const c = self.peek();
            if (c == quote) {
                // Validate the source text of the literal, not the decoded
                // bytes. Both may hold lone surrogates (WTF-8): a
                // SourceCharacter is any code point, and so is an escape.
                if (!std.unicode.wtf8ValidateSlice(self.source[content_start..self.pos])) return error.InvalidUtf8;
                const tail = self.source[run_start..self.pos];
                // At the closing quote the decoded length is known.
                const size = buf.items.len + tail.len;
                if (size > buf.capacity) try buf.ensureTotalCapacityPrecise(self.allocator, size);
                buf.appendSliceAssumeCapacity(tail);
                self.bump();
                const owned = try buf.toOwnedSlice(self.allocator);
                self.emitInto(out, .string, .{ .str = .{
                    .bytes = owned,
                    .contains_escape = true,
                    .contains_legacy_escape = contains_legacy_escape,
                    .sep = quote,
                } });
                return;
            }
            if (c == '\n' or c == '\r') return error.UnterminatedString;
            if (c == '\\') {
                if (run_start != self.pos) try buf.appendSlice(self.allocator, self.source[run_start..self.pos]);
                self.bump();
                contains_legacy_escape = (try self.decodeStringEscape(&buf, false)) or contains_legacy_escape;
                run_start = self.pos;
                continue;
            }
            self.bump();
        }
        return error.UnterminatedString;
    }

    fn decodeStringEscape(self: *Lexer, out: *ByteList, in_template: bool) Error!bool {
        if (self.pos >= self.source.len) return error.InvalidEscape;
        const c = self.peek();
        switch (c) {
            'n' => {
                self.bump();
                try out.append(self.allocator, '\n');
            },
            't' => {
                self.bump();
                try out.append(self.allocator, '\t');
            },
            'r' => {
                self.bump();
                try out.append(self.allocator, '\r');
            },
            'b' => {
                self.bump();
                try out.append(self.allocator, 0x08);
            },
            'f' => {
                self.bump();
                try out.append(self.allocator, 0x0C);
            },
            'v' => {
                self.bump();
                try out.append(self.allocator, 0x0B);
            },
            '0' => {
                if (self.pos + 1 < self.source.len and isDecimalDigit(self.peekAt(1))) {
                    if (self.is_strict_mode or in_template) return error.LegacyOctalInStrictMode;
                    try appendUtf8(out, self.allocator, try self.consumeLegacyOctalEscape());
                    return true;
                }
                self.bump();
                try out.append(self.allocator, 0);
            },
            'x' => {
                self.bump();
                if (self.remaining() < 2) return error.InvalidEscape;
                const h1 = self.peek();
                const h2 = self.peekAt(1);
                if (!unicode.isAsciiHexDigitByte(h1) or !unicode.isAsciiHexDigitByte(h2)) return error.InvalidEscape;
                self.bump();
                self.bump();
                try appendUtf8(out, self.allocator, @intCast(hexNibble(h1) * 16 + hexNibble(h2)));
            },
            'u' => {
                // unicode escape (surrogate pair handled below)
                const cp = try self.consumeUnicodeEscapeAfterBackslash(true);
                try appendUtf8(out, self.allocator, cp);
            },
            '\n' => {
                self.bump();
            }, // line continuation
            '\r' => {
                self.bump();
                _ = self.eat('\n');
            },
            // U+2028 / U+2029 line continuation
            0xE2 => {
                if (self.remaining() >= 3 and self.source[self.pos + 1] == 0x80) {
                    const b3 = self.source[self.pos + 2];
                    if (b3 == 0xA8 or b3 == 0xA9) {
                        self.pos += 3;
                        self.line += 1;
                        self.col = 1;
                        return false;
                    }
                }
                // not a line separator: treat E2 byte as literal escape
                self.bump();
                try out.append(self.allocator, 0xE2);
            },
            else => {
                // Legacy octal (\1..\7) is rejected in strict mode and in
                // template literals; QuickJS reports it via curFunc->is_strict_mode.
                if (c >= '1' and c <= '7') {
                    if (self.is_strict_mode or in_template) return error.LegacyOctalInStrictMode;
                    try appendUtf8(out, self.allocator, try self.consumeLegacyOctalEscape());
                    return true;
                }
                if ((self.is_strict_mode or in_template) and (c == '8' or c == '9')) return error.LegacyOctalInStrictMode;
                // identity escape: \\, \', \", \`, etc.
                self.bump();
                try out.append(self.allocator, c);
                if (c == '8' or c == '9') return true;
            },
        }
        return false;
    }

    fn consumeLegacyOctalEscape(self: *Lexer) Error!u21 {
        const first = self.peek();
        var value: u16 = first - '0';
        self.bump();
        var remaining_digits: u8 = if (first >= '0' and first <= '3') 2 else 1;
        while (remaining_digits > 0 and self.pos < self.source.len) : (remaining_digits -= 1) {
            const d = self.peek();
            if (d < '0' or d > '7') break;
            value = value * 8 + (d - '0');
            self.bump();
        }
        return @intCast(value);
    }

    /// Called after a backslash has been consumed; the next byte is `u`.
    /// Returns the decoded code point. Handles surrogate pair joining
    /// when the next thing is also a `\uXXXX` escape forming a valid
    /// surrogate pair.
    /// `join_surrogates`: strings and templates combine `\uD83D\uDE00` into
    /// one code point; an identifier escape must denote one code point by
    /// itself, so a surrogate there stays lone (and is rejected).
    fn consumeUnicodeEscapeAfterBackslash(self: *Lexer, join_surrogates: bool) Error!u21 {
        if (self.pos >= self.source.len or self.peek() != 'u') return error.InvalidUnicodeEscape;
        self.bump();
        if (self.eat('{')) {
            var value: u32 = 0;
            var saw_digit = false;
            while (self.pos < self.source.len and self.peek() != '}') {
                const d = self.peek();
                if (!unicode.isAsciiHexDigitByte(d)) return error.InvalidUnicodeEscape;
                value = value * 16 + hexNibble(d);
                if (value > 0x10FFFF) return error.InvalidUnicodeEscape;
                saw_digit = true;
                self.bump();
            }
            if (!saw_digit or self.pos >= self.source.len) return error.InvalidUnicodeEscape;
            self.bump(); // }
            return @intCast(value);
        }
        const cp1 = try self.consumeFourHex();
        // Surrogate pair: \uD800-\uDBFF followed by \uDC00-\uDFFF
        if (join_surrogates and cp1 >= 0xD800 and cp1 <= 0xDBFF and self.remaining() >= 6 and
            self.peek() == '\\' and self.peekAt(1) == 'u' and self.peekAt(2) != '{')
        {
            const second_escape_pos = self.pos;
            const second_escape_line = self.line;
            const second_escape_col = self.col;
            self.bump();
            self.bump();
            const cp2 = try self.consumeFourHex();
            if (cp2 >= 0xDC00 and cp2 <= 0xDFFF) {
                return 0x10000 + ((@as(u21, cp1) - 0xD800) << 10) + (@as(u21, cp2) - 0xDC00);
            }
            // Not a low surrogate: per spec each lone surrogate is its
            // own code unit. Leave the second escape for the string scanner
            // to consume on the next iteration.
            self.pos = second_escape_pos;
            self.line = second_escape_line;
            self.col = second_escape_col;
            return @as(u21, cp1);
        }
        return @as(u21, cp1);
    }

    fn consumeUnicodeEscape(self: *Lexer) Error!u21 {
        if (self.pos >= self.source.len or self.peek() != '\\') return error.InvalidUnicodeEscape;
        self.bump();
        return self.consumeUnicodeEscapeAfterBackslash(false);
    }

    fn consumeFourHex(self: *Lexer) Error!u16 {
        if (self.remaining() < 4) return error.InvalidUnicodeEscape;
        var v: u16 = 0;
        var i: u8 = 0;
        while (i < 4) : (i += 1) {
            const d = self.peek();
            if (!unicode.isAsciiHexDigitByte(d)) return error.InvalidUnicodeEscape;
            v = v * 16 + hexNibble(d);
            self.bump();
        }
        return v;
    }

    // ---- templates ---------------------------------------------------

    const TemplatePhase = enum { head_or_no_subst, middle_or_tail };

    fn lexTemplate(self: *Lexer, out: *t.Token, phase: TemplatePhase) Error!void {
        return self.lexTemplateBody(out, phase, true);
    }

    fn lexTemplateBody(self: *Lexer, out: *t.Token, phase: TemplatePhase, expect_open_byte: bool) Error!void {
        if (expect_open_byte) {
            if (phase == .head_or_no_subst) {
                std.debug.assert(self.peek() == '`');
                self.bump();
            } else {
                std.debug.assert(self.peek() == '}');
                self.bump();
            }
        }
        const start = self.pos;
        var run_start = start;
        var cooked_buf = ByteList.empty;
        defer cooked_buf.deinit(self.allocator);
        var cooked_invalid = false;

        while (self.pos < self.source.len) {
            const c = self.peek();
            if (c == '`' or (c == '$' and self.peekAt(1) == '{')) break;
            if (c == '\\' or c == '\r') {
                try cooked_buf.appendSlice(self.allocator, self.source[run_start..self.pos]);
                self.bump();
                if (c == '\\') {
                    _ = self.decodeStringEscape(&cooked_buf, true) catch |err| switch (err) {
                        error.InvalidEscape, error.InvalidUnicodeEscape, error.LegacyOctalInStrictMode => cooked_invalid = true,
                        else => |other| return other,
                    };
                } else {
                    _ = self.eat('\n');
                    try cooked_buf.append(self.allocator, '\n');
                }
                run_start = self.pos;
            } else self.bump();
        }
        if (self.pos == self.source.len) return error.UnterminatedTemplate;

        const spelling = self.source[start..self.pos];
        if (!std.unicode.wtf8ValidateSlice(spelling)) return error.InvalidUtf8;
        // As with plain string tokens, unchanged text lives in the lexer source.
        // Escapes affect the cooked value. Only CR and CRLF affect the raw value.
        const cooked = if (run_start == start) spelling else blk: {
            try cooked_buf.appendSlice(self.allocator, self.source[run_start..self.pos]);
            break :blk try cooked_buf.toOwnedSlice(self.allocator);
        };
        errdefer if (run_start != start) self.allocator.free(cooked);
        const raw = if (run_start != start and std.mem.indexOfScalar(u8, spelling, '\r') != null) blk: {
            var normalized = ByteList.empty;
            defer normalized.deinit(self.allocator);
            try appendNormalizedTemplateRaw(&normalized, self.allocator, spelling);
            break :blk try normalized.toOwnedSlice(self.allocator);
        } else spelling;

        const substitution = self.peek() == '$';
        self.bump();
        if (substitution) self.bump();
        const part: t.TemplatePart = switch (phase) {
            .head_or_no_subst => if (substitution) .head else .no_substitution,
            .middle_or_tail => if (substitution) .middle else .tail,
        };
        self.emitInto(out, .template, .{ .str = .{
            .bytes = cooked,
            .raw_bytes = raw,
            .cooked_invalid = cooked_invalid,
            .sep = '`',
            .template = part,
        } });
    }

    fn appendNormalizedTemplateRaw(
        out: *ByteList,
        allocator: std.mem.Allocator,
        bytes: []const u8,
    ) Error!void {
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            if (b == '\r') {
                try out.append(allocator, '\n');
                i += 1;
                if (i < bytes.len and bytes[i] == '\n') i += 1;
                continue;
            }
            try out.append(allocator, b);
            i += 1;
        }
    }

    // ---- regex -------------------------------------------------------

    fn lexRegexp(self: *Lexer, out: *t.Token) Error!void {
        std.debug.assert(self.peek() == '/');
        self.bump(); // leading /
        const pat_start = self.pos;
        var in_class = false;
        var escaped = false;
        while (self.pos < self.source.len) {
            const c = self.peek();
            if (c == '\n' or c == '\r') return error.UnterminatedRegExp;
            if (nonAsciiLineTerminator(self.source[self.pos..]) != null) return error.UnterminatedRegExp;
            if (escaped) {
                escaped = false;
                self.bump();
                continue;
            }
            if (c == '\\') {
                escaped = true;
                self.bump();
                continue;
            }
            if (c == '[') {
                in_class = true;
                self.bump();
                continue;
            }
            if (c == ']') {
                in_class = false;
                self.bump();
                continue;
            }
            if (c == '/' and !in_class) break;
            self.bump();
        }
        if (self.pos >= self.source.len) return error.UnterminatedRegExp;
        const pat_end = self.pos;
        self.bump(); // closing /
        const flags_start = self.pos;
        while (self.pos < self.source.len) {
            const c = self.peek();
            if (isAsciiIdentContinue(c) or (c >= 0x80 and nonAsciiWhiteSpace(self.source[self.pos..]) == null)) {
                self.bump();
            } else break;
        }
        self.emitInto(out, .regexp, .{ .regexp = .{
            .pattern = self.source[pat_start..pat_end],
            .flags = self.source[flags_start..self.pos],
        } });
    }

    // ---- punctuators -------------------------------------------------

    fn lexPunctuator(self: *Lexer, out: *t.Token) Error!void {
        const c = self.peek();
        switch (c) {
            '+' => return self.lexPlus(out),
            '-' => return self.lexMinus(out),
            '*' => return self.lexStar(out),
            '/' => return self.lexSlash(out),
            '%' => return self.lexPercent(out),
            '=' => return self.lexEquals(out),
            '!' => return self.lexBang(out),
            '<' => return self.lexLt(out),
            '>' => return self.lexGt(out),
            '&' => return self.lexAmp(out),
            '|' => return self.lexPipe(out),
            '^' => return self.lexCaret(out),
            '?' => return self.lexQuestion(out),
            '~', '(', ')', '[', ']', '{', '}', ',', ';', ':' => {
                self.bump();
                self.emitPunct(out, @fromBackingInt(@intCast(c)));
            },
            else => {
                self.bump();
                return error.InvalidIdentifier;
            },
        }
    }

    fn lexPlus(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.pos < self.source.len) {
            if (self.peek() == '+') {
                self.bump();
                self.emitPunct(out, .inc);
                return;
            }
            if (self.peek() == '=') {
                self.bump();
                self.emitPunct(out, .plus_assign);
                return;
            }
        }
        self.emitPunct(out, .plus);
    }

    fn lexMinus(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.pos < self.source.len) {
            if (self.peek() == '-') {
                self.bump();
                self.emitPunct(out, .dec);
                return;
            }
            if (self.peek() == '=') {
                self.bump();
                self.emitPunct(out, .minus_assign);
                return;
            }
        }
        self.emitPunct(out, .minus);
    }

    fn lexStar(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.pos < self.source.len) {
            if (self.peek() == '*') {
                self.bump();
                if (self.eat('=')) {
                    self.emitPunct(out, .pow_assign);
                    return;
                }
                self.emitPunct(out, .pow);
                return;
            }
            if (self.peek() == '=') {
                self.bump();
                self.emitPunct(out, .mul_assign);
                return;
            }
        }
        self.emitPunct(out, .star);
    }

    fn lexSlash(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.eat('=')) {
            self.emitPunct(out, .div_assign);
            return;
        }
        self.emitPunct(out, .slash);
    }

    fn lexPercent(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.eat('=')) {
            self.emitPunct(out, .mod_assign);
            return;
        }
        self.emitPunct(out, .percent);
    }

    fn lexEquals(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.pos < self.source.len) {
            if (self.peek() == '=') {
                self.bump();
                if (self.eat('=')) {
                    self.emitPunct(out, .strict_eq);
                    return;
                }
                self.emitPunct(out, .eq);
                return;
            }
            if (self.peek() == '>') {
                self.bump();
                self.emitPunct(out, .arrow);
                return;
            }
        }
        self.emitPunct(out, .assign);
    }

    fn lexBang(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.eat('=')) {
            if (self.eat('=')) {
                self.emitPunct(out, .strict_neq);
                return;
            }
            self.emitPunct(out, .neq);
            return;
        }
        self.emitPunct(out, .bang);
    }

    fn lexLt(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.pos < self.source.len) {
            if (self.peek() == '=') {
                self.bump();
                self.emitPunct(out, .lte);
                return;
            }
            if (self.peek() == '<') {
                self.bump();
                if (self.eat('=')) {
                    self.emitPunct(out, .shl_assign);
                    return;
                }
                self.emitPunct(out, .shl);
                return;
            }
        }
        self.emitPunct(out, .lt);
    }

    fn lexGt(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.pos < self.source.len) {
            if (self.peek() == '=') {
                self.bump();
                self.emitPunct(out, .gte);
                return;
            }
            if (self.peek() == '>') {
                self.bump();
                if (self.eat('>')) {
                    if (self.eat('=')) {
                        self.emitPunct(out, .shr_assign);
                        return;
                    }
                    self.emitPunct(out, .shr);
                    return;
                }
                if (self.eat('=')) {
                    self.emitPunct(out, .sar_assign);
                    return;
                }
                self.emitPunct(out, .sar);
                return;
            }
        }
        self.emitPunct(out, .gt);
    }

    fn lexAmp(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.pos < self.source.len) {
            if (self.peek() == '&') {
                self.bump();
                if (self.eat('=')) {
                    self.emitPunct(out, .land_assign);
                    return;
                }
                self.emitPunct(out, .land);
                return;
            }
            if (self.peek() == '=') {
                self.bump();
                self.emitPunct(out, .and_assign);
                return;
            }
        }
        self.emitPunct(out, .amp);
    }

    fn lexPipe(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.pos < self.source.len) {
            if (self.peek() == '|') {
                self.bump();
                if (self.eat('=')) {
                    self.emitPunct(out, .lor_assign);
                    return;
                }
                self.emitPunct(out, .lor);
                return;
            }
            if (self.peek() == '=') {
                self.bump();
                self.emitPunct(out, .or_assign);
                return;
            }
        }
        self.emitPunct(out, .pipe);
    }

    fn lexCaret(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.eat('=')) {
            self.emitPunct(out, .xor_assign);
            return;
        }
        self.emitPunct(out, .caret);
    }

    fn lexQuestion(self: *Lexer, out: *t.Token) Error!void {
        self.bump();
        if (self.pos < self.source.len) {
            if (self.peek() == '?') {
                self.bump();
                if (self.eat('=')) {
                    self.emitPunct(out, .double_question_mark_assign);
                    return;
                }
                self.emitPunct(out, .double_question_mark);
                return;
            }
            if (self.peek() == '.' and !isDecimalDigit(self.peekAt(1))) {
                self.bump();
                self.emitPunct(out, .question_mark_dot);
                return;
            }
        }
        self.emitPunct(out, .question);
    }

    // ---- utf-8 -------------------------------------------------------

    fn decodeUtf8(self: *Lexer) Error!u21 {
        const b0 = self.peek();
        var len: usize = 0;
        if (b0 < 0x80) len = 1 else if ((b0 & 0xE0) == 0xC0) len = 2 else if ((b0 & 0xF0) == 0xE0) len = 3 else if ((b0 & 0xF8) == 0xF0) len = 4 else return error.InvalidUtf8;

        if (self.remaining() < len) return error.InvalidUtf8;
        const slice = self.source[self.pos..][0..len];
        const cp = std.unicode.utf8Decode(slice) catch return error.InvalidUtf8;
        // Bump byte-by-byte (we treat all bytes as a single column).
        self.pos += len;
        self.col += 1;
        return cp;
    }
};

fn isAsciiIdentStart(c: u8) bool {
    return unicode.isAsciiIdentifierStartByte(c);
}

fn isAsciiIdentContinue(c: u8) bool {
    return unicode.isAsciiIdentifierPartByte(c);
}

fn hexNibble(c: u8) u16 {
    return unicode.asciiHexDigitValueByte(c).?;
}

fn appendUtf8(out: *ByteList, allocator: std.mem.Allocator, cp: u21) !void {
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buf) catch {
        // Encode lone surrogates as 3-byte ED A0..BF (CESU-8-style),
        // matching how V8/QuickJS surface lone surrogate escapes.
        if (cp >= 0xD800 and cp <= 0xDFFF) {
            try out.append(allocator, 0xED);
            try out.append(allocator, @intCast(0xA0 + ((cp - 0xD800) >> 6)));
            try out.append(allocator, @intCast(0x80 | ((cp - 0xD800) & 0x3F)));
            return;
        }
        return error.InvalidUnicodeEscape;
    };
    try out.appendSlice(allocator, buf[0..len]);
}

fn isHexDigit(c: u8) bool {
    return unicode.isAsciiHexDigitByte(c);
}

fn isOctalDigit(c: u8) bool {
    return unicode.isAsciiOctalDigitByte(c);
}

fn isBinaryDigit(c: u8) bool {
    return unicode.isAsciiBinaryDigitByte(c);
}

fn isDecimalDigit(c: u8) bool {
    return unicode.isAsciiDigitByte(c);
}

fn consumeDigitRun(self: *Lexer, comptime isDigit: fn (u8) bool) bool {
    var any = false;
    var prev_sep = false;
    while (self.pos < self.source.len) {
        const c = self.peek();
        if (isDigit(c)) {
            any = true;
            prev_sep = false;
            self.bump();
        } else if (c == '_') {
            if (!any or prev_sep) return false;
            prev_sep = true;
            self.bump();
        } else break;
    }
    return any and !prev_sep;
}

fn consumeHexDigits(self: *Lexer) bool {
    return consumeDigitRun(self, isHexDigit);
}

fn consumeOctalDigits(self: *Lexer) bool {
    return consumeDigitRun(self, isOctalDigit);
}

fn consumeBinaryDigits(self: *Lexer) bool {
    return consumeDigitRun(self, isBinaryDigit);
}

fn consumeDecDigits(self: *Lexer) bool {
    return consumeDigitRun(self, isDecimalDigit);
}

fn consumeDecDigitsRequired(self: *Lexer) Error!void {
    if (!consumeDecDigits(self)) return error.InvalidNumber;
}

fn consumeOptionalFractionDigits(self: *Lexer) Error!void {
    if (self.pos >= self.source.len) return;
    const c = self.peek();
    if (isDecimalDigit(c) or c == '_') {
        if (!consumeDecDigits(self)) return error.InvalidNumber;
    }
}

fn decimalBigIntHasInvalidLeadingZero(lexeme: []const u8) bool {
    if (lexeme.len < 2 or lexeme[lexeme.len - 1] != 'n') return false;
    var digit_count: usize = 0;
    var first_digit: u8 = 0;
    for (lexeme[0 .. lexeme.len - 1]) |c| {
        if (c == '_') continue;
        if (digit_count == 0) first_digit = c;
        digit_count += 1;
    }
    return digit_count > 1 and first_digit == '0';
}

fn isLegacyOctalInteger(lexeme: []const u8) bool {
    if (lexeme.len < 2 or lexeme[0] != '0') return false;
    for (lexeme[1..]) |c| {
        if (c < '0' or c > '7') return false;
    }
    return true;
}

/// A decimal literal with a leading `0` and more digits (Annex B): a
/// LegacyOctalIntegerLiteral takes no fraction, exponent, or separator; a
/// NonOctalDecimalIntegerLiteral (`08`, `09.5`) parses as decimal but takes
/// no separator. Both are errors in strict code. Null means "plain decimal".
fn legacyOrNonOctalDecimalValue(self: *Lexer, lexeme: []const u8) !?f64 {
    if (lexeme.len < 2 or lexeme[0] != '0') return null;
    const integer_end = std.mem.indexOfAny(u8, lexeme, ".eE") orelse lexeme.len;
    const integer_part = lexeme[0..integer_end];
    var has_separator = false;
    var all_octal = true;
    var digit_count: usize = 0;
    for (integer_part) |c| {
        switch (c) {
            '_' => has_separator = true,
            '0'...'7' => digit_count += 1,
            '8', '9' => {
                digit_count += 1;
                all_octal = false;
            },
            else => {},
        }
    }
    if (digit_count <= 1) return null;
    if (has_separator) return error.InvalidNumber;
    if (self.is_strict_mode) return error.LegacyOctalInStrictMode;
    if (!all_octal) return null;
    if (integer_end != lexeme.len) return error.InvalidNumber;
    // Any number of digits: parse as `0o<digits>` for the correctly rounded
    // double instead of accumulating in a fixed-width integer.
    const prefixed = try self.allocator.alloc(u8, integer_part.len + 2);
    defer self.allocator.free(prefixed);
    prefixed[0] = '0';
    prefixed[1] = 'o';
    @memcpy(prefixed[2..], integer_part);
    return parseNumberLiteral(prefixed) orelse error.InvalidNumber;
}

/// qjs `js_parse_number` -> `js_atof` with `ATOD_ACCEPT_BIN_OCT |
/// ATOD_ACCEPT_UNDERSCORES`. The lexer has already fixed the extent of
/// the literal and validated separator placement; legacy octal and the
/// BigInt suffix are handled before reaching here.
fn parseNumberLiteral(lexeme: []const u8) ?f64 {
    return number_format.parseNumberExact(lexeme, 0, .{ .accept_bin_oct = true, .accept_underscores = true });
}

pub const NonAsciiWhiteSpace = struct { len: u8, line_terminator: bool };

/// Byte length of a leading U+2028/U+2029, taken from `nonAsciiWhiteSpace`.
fn nonAsciiLineTerminator(bytes: []const u8) ?u8 {
    const space = nonAsciiWhiteSpace(bytes) orelse return null;
    return if (space.line_terminator) space.len else null;
}

/// The non-ASCII WhiteSpace or LineTerminator (U+2028/U+2029) starting
/// `bytes`: NBSP, U+1680, U+2000-200A, U+202F, U+205F, U+3000 and ZWNBSP.
pub fn nonAsciiWhiteSpace(bytes: []const u8) ?NonAsciiWhiteSpace {
    if (bytes.len >= 2 and bytes[0] == 0xC2 and bytes[1] == 0xA0) return .{ .len = 2, .line_terminator = false };
    if (bytes.len < 3) return null;
    const b1 = bytes[0];
    const b2 = bytes[1];
    const b3 = bytes[2];
    const space: NonAsciiWhiteSpace = .{ .len = 3, .line_terminator = false };
    if (b1 == 0xE1 and b2 == 0x9A and b3 == 0x80) return space;
    if (b1 == 0xE2 and b2 == 0x80) {
        if (b3 >= 0x80 and b3 <= 0x8A or b3 == 0xAF) return space;
        if (b3 == 0xA8 or b3 == 0xA9) return .{ .len = 3, .line_terminator = true };
    }
    if (b1 == 0xE2 and b2 == 0x81 and b3 == 0x9F) return space;
    if (b1 == 0xE3 and b2 == 0x80 and b3 == 0x80) return space;
    if (b1 == 0xEF and b2 == 0xBB and b3 == 0xBF) return space;
    return null;
}
