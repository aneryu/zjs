//! Traced flat strings, deferred ropes, and code-unit operations.
//!
//! A string JSValue names either a flat `String` or a `StringRope`; rope nodes
//! trace both children and materialize a stable flat
//! body on first borrowed-content read. Allocation and release always go
//! through the originating Runtime. QuickJS source map:
//! `JSString`/`JSStringRope`. Core and higher layers may
//! import this module; it has no exec/binding dependency.

const atom_mod = @import("atom.zig");
const gc = @import("gc.zig");
const gc_visit = @import("gc_visit.zig");
const gc_block_heap = @import("gc_block_heap.zig");
const unicode = @import("../libs/unicode.zig");
const runtime_owner = @import("../runtime.zig");
const JSRuntime = runtime_owner.JSRuntime;
const roots_mod = @import("roots.zig");
const JSValue = @import("value.zig").JSValue;
const ValueTag = @import("value.zig").Tag;

const StringError = error{
    InvalidUtf8,
};

/// Pure flat projection: no allocation, collection, or rope cache mutation.
/// A linearized rope still has a rope tag and is not a flat value.
pub fn asFlat(value: JSValue) ?*String {
    return value.asStringBodyRaw();
}

/// Explicit materialization boundary. Both slots must remain registered for
/// the call. Failure preserves the output and the input's value; successful
/// materialization may cache a flat body inside the input rope. Aliasing is
/// supported. The result belongs to the output root, not a borrowed pointer.
pub fn ensureFlat(rt: *JSRuntime, input: roots_mod.RootedValueRef, output: roots_mod.MutableRootedValueRef) !void {
    const source = try input.get(rt);
    try output.validate(rt);
    const flat = asFlat(source) orelse blk: {
        const rope = source.ropeBody() orelse return error.ExpectedString;
        if (rope.rt != rt) return error.WrongRuntime;
        // Ropes, flat strings and tail buffers are currently stable-address
        // carriers. The registered input keeps the complete graph alive
        // across flatten's allocation; Object-only nursery movement does not
        // invalidate this borrowed rope body.
        break :blk try rope.flatten();
    };
    try output.set(rt, flat.value());
}

/// Maximum string length in code units, mirroring QuickJS `JS_STRING_LEN_MAX`
/// ((1 << 30) - 1, quickjs.c). Every creation/concat path enforces it
/// (`error.StringTooLong` -> InternalError "string too long", the qjs
/// JS_ThrowInternalError sites at quickjs.c); without it the
/// packed u31 `len_meta.len` field wraps at 2^31 and `.length` goes negative.
pub const max_length: usize = (1 << 30) - 1;

/// Deferred concatenation node (QuickJS `JSStringRope` analogue). A rope is a
/// traced heap object reached through a `JSValue` tagged
/// `Tag.string_rope` (never a `*String`). It owns its `left`/`right` children
/// as `JSValue`s (each may itself be a flat `Tag.string` or another
/// `Tag.string_rope`, so rope-of-rope chains are handled). Generic ropes keep
/// only the QJS-like tree state plus the runtime needed by the infallible
/// borrowed-string API.
///
/// The first content read MATERIALIZES the rope into a flat `*String`
/// (`flatten`, mirroring qjs `js_linearize_string_rope`) and caches it in
/// `left` with `depth == 0`, releasing the former children. This
/// mirrors qjs's linearized `left=flat, right=empty` representation without a
/// separate flat/hash payload. All borrowed slices returned to readers point
/// into that owned flat string, so they stay valid for as long as the rope
/// object is alive. Like QuickJS, a `Tag.string_rope` value stores the rope
/// body pointer.
pub const StringRope = struct {
    left: JSValue,
    right: JSValue,
    /// `asStringBody()` has no context/runtime argument, so zjs retains this
    /// one pointer for on-demand linearization. QJS receives `JSContext *` at
    /// its linearization call site and therefore does not need it in the node.
    rt: *JSRuntime,
    /// TGC S2-i: the shared tail buffer this node is a DEPENDENT VIEW of.
    /// Non-null makes the node a leaf whose content is `buffer[0..len]`;
    /// `left`/`right` are then undefined-valued and `depth` is one.
    /// Null is the ordinary QJS-shaped `left ++ right` node.
    buffer: ?*StringBuffer = null,
    /// Total length in code units.
    /// QJS uses uint32_t and caps strings below 2^30; keep the same width.
    len: u32,
    /// Maximum child depth plus one, matching QuickJS `JSStringRope.depth`.
    /// Generic concatenation rebalances once this exceeds
    /// `String.rope_max_depth`, keeping reads (StringValueIterator's fixed
    /// stack) bounded. Zero is reserved for an already-linearized rope.
    depth: u8,
    wide: bool,
    /// TGC S2-i: append rights on `buffer`. At most ONE live node per buffer
    /// carries it, which is what replaces the retired `rc == 1` uniqueness
    /// test: `r = s + x` moves the right from `s` to `r`, so a second
    /// `s + y` finds `s` inextensible and copies instead of overwriting the
    /// bytes `s` still names. Always false when `buffer == null`.
    extensible: bool = false,
    reserved: u8 = 0,

    comptime {
        std.debug.assert(@sizeOf(StringRope) == 40);
        std.debug.assert(@alignOf(StringRope) == 8);
        std.debug.assert(@offsetOf(StringRope, "left") == 0);
        std.debug.assert(@offsetOf(StringRope, "right") == 8);
        std.debug.assert(@offsetOf(StringRope, "rt") == 16);
        std.debug.assert(@offsetOf(StringRope, "buffer") == 24);
        std.debug.assert(@offsetOf(StringRope, "len") == 32);
        std.debug.assert(@offsetOf(StringRope, "depth") == 36);
        std.debug.assert(@offsetOf(StringRope, "wide") == 37);
        std.debug.assert(@offsetOf(StringRope, "extensible") == 38);
    }

    /// Size of the collector metadata prefix ahead of a rope node.
    pub const metadata_prefix_size: usize = std.mem.alignForward(usize, gc.string_prefix_size, @alignOf(StringRope));

    /// Unified collector handle. String-family handles are their body pointer;
    /// the metadata is immediately before the body.
    pub inline fn header(self: *const StringRope) *gc.Header {
        return @ptrCast(@alignCast(@constCast(self)));
    }

    pub inline fn fromHeader(hdr: *gc.Header) *StringRope {
        return @ptrCast(@alignCast(hdr));
    }

    /// The `Metadata` word at the allocation base (`nodePtr - 8`).
    pub inline fn metadata(self: *const StringRope) *gc.Metadata {
        const base: [*]u8 = @ptrCast(@constCast(self));
        return @ptrCast(@alignCast(base - metadata_prefix_size));
    }

    /// A `Tag.string_rope` JSValue pointing at this node.
    pub fn value(self: *StringRope) JSValue {
        return JSValue.stringRope(self.header());
    }

    pub fn isWide(self: *const StringRope) bool {
        return self.wide;
    }

    pub fn len_(self: *const StringRope) usize {
        return @intCast(self.len);
    }

    /// QJS recognizes a linearized rope by an empty-string right child. zjs
    /// reserves depth zero for the same state, avoiding another field and an
    /// empty-string retain in every materialized rope.
    pub fn isLinearized(self: *const StringRope) bool {
        return self.depth == 0;
    }

    pub fn flatString(self: *const StringRope) ?*String {
        if (!self.isLinearized()) return null;
        return self.left.asStringBodyRaw();
    }

    /// TGC S2-i: the code units a dependent view names, or null for an
    /// ordinary `left ++ right` node. Every rope reader tests this in the
    /// same place it tests `flatString`: a view is a LEAF, so the tree walk
    /// below it must not run (its `left`/`right` are undefined values).
    pub inline fn bufferView(self: *const StringRope) ?String.ResolvedData {
        const buf = self.buffer orelse return null;
        return buf.prefix(self.len);
    }

    /// Can `self` still take an in-place append? Only the single node holding
    /// the buffer's append right may, and only while the node is the buffer's
    /// current end (`len` is the used prefix).
    pub inline fn isExtensibleView(self: *const StringRope) bool {
        return self.extensible and self.buffer != null;
    }

    /// Materializes this rope into a flat `*String` and caches that value in
    /// `left`, releasing the old child nodes and the tail buffer by dropping
    /// those edges. Returns a BORROWED pointer to the cached flat string, kept
    /// alive by the rope. Idempotent. On allocation failure the rope is left
    /// untouched.
    pub fn flatten(self: *StringRope) !*String {
        if (self.flatString()) |flat| return flat;
        const rt = self.rt;
        const total_len: usize = @intCast(self.len);
        // Allocation can reenter materialization and replace a tail-buffer
        // edge with a cached flat body. Acquire backing storage only AFTER
        // allocation: copyRopeContent observes the current representation.
        // The source must be rooted by the caller throughout this operation.
        const flat = if (self.wide) blk: {
            const s = try String.createUninitialized(rt, .utf16, total_len);
            errdefer String.destroyFlat(rt, s);
            copyRopeContent(u16, self, s.utf16Mut());
            break :blk s;
        } else blk: {
            const s = try String.createUninitialized(rt, .latin1, total_len);
            errdefer String.destroyFlat(rt, s);
            copyRopeContent(u8, self, s.latin1Mut());
            writeLatin1Terminator(s.latin1Mut());
            break :blk s;
        };
        // The rope is a heap owner adopting a fresh (young / possibly
        // unmarked) child.
        rt.gc.generationalBarrierValue(@ptrCast(@alignCast(self)), flat.value());
        self.left = flat.value();
        self.right = JSValue.undefinedValue();
        // Dropping the buffer edge is the same class of write `right` above
        // takes: the linearized node owns its flat child and nothing else.
        // The append right goes with it -- a linearized node is never a
        // concat accumulator again.
        self.buffer = null;
        self.extensible = false;
        self.depth = 0;
        return flat;
    }

    /// Infallible flatten used by borrowed-slice readers that cannot propagate
    /// errors (`resolveData`). On OOM it calls `collectFull` and retries once;
    /// a second failure is fatal.
    pub fn flattenInfallible(self: *StringRope) *String {
        return self.flatten() catch {
            _ = self.rt.collectFull() catch {}; // engine-frames-active trigger
            return self.flatten() catch @panic("zjs: out of memory while flattening string rope");
        };
    }

    /// Content hash without materialization. Flat children keep their normal
    /// cache; the rope itself has no duplicate hash field, matching QJS.
    pub fn contentHash(self: *StringRope) u32 {
        return stringValueContentHash(self.value()).?;
    }
};

/// TGC S2-i: the extensible tail buffer a chain of dependent rope views
/// shares (SpiderMonkey's extensible/dependent string pair, minus the
/// refcount its exclusivity test used to need -- see `StringRope.extensible`).
///
/// A bare storage carrier of GC kind `.string_buffer`: no out-edges, no
/// destructor, no JSValue names it. It is kept alive by the `storageCell`
/// edge every viewing rope node reports, and returned by the bitmap sweep
/// (block cell) or the extent sweep, exactly like a flat body without the
/// atom handshake.
///
/// Layout mirrors `String`: an eight-byte collector `Metadata` prefix, then
/// this header, then the code-unit FAM. `capacity` counts CODE UNITS, so a
/// wide buffer holds `capacity` u16s.
pub const StringBuffer = struct {
    capacity: u32,
    is_wide: bool,
    reserved: [3]u8 = .{ 0, 0, 0 },

    /// Byte offset from the header to the code-unit FAM. Same reasoning as
    /// `payload_offset` for `String`: the 8-aligned allocation base plus an
    /// 8-byte header keeps the u16 payload u16-aligned.
    pub const units_offset: usize = 8;

    comptime {
        std.debug.assert(@sizeOf(StringBuffer) == 8);
        std.debug.assert(@alignOf(StringBuffer) == 4);
        std.debug.assert(@offsetOf(StringBuffer, "capacity") == 0);
        std.debug.assert(@offsetOf(StringBuffer, "is_wide") == 4);
        std.debug.assert(units_offset % @alignOf(u16) == 0);
    }

    pub inline fn header(self: *const StringBuffer) *gc.Header {
        return @ptrCast(@alignCast(@constCast(self)));
    }

    pub inline fn fromHeader(hdr: *gc.Header) *StringBuffer {
        return @ptrCast(@alignCast(hdr));
    }

    inline fn unitsPtr(self: *const StringBuffer) [*]u8 {
        const base: [*]u8 = @ptrCast(@constCast(self));
        return base + units_offset;
    }

    pub inline fn latin1(self: *StringBuffer) []u8 {
        std.debug.assert(!self.is_wide);
        return self.unitsPtr()[0..self.capacity];
    }

    pub inline fn utf16(self: *StringBuffer) []u16 {
        std.debug.assert(self.is_wide);
        const units: [*]u16 = @ptrCast(@alignCast(self.unitsPtr()));
        return units[0..self.capacity];
    }

    pub inline fn latin1Const(self: *const StringBuffer) []const u8 {
        std.debug.assert(!self.is_wide);
        return self.unitsPtr()[0..self.capacity];
    }

    pub inline fn utf16Const(self: *const StringBuffer) []const u16 {
        std.debug.assert(self.is_wide);
        const units: [*]const u16 = @ptrCast(@alignCast(self.unitsPtr()));
        return units[0..self.capacity];
    }

    /// The first `used` code units as a reader-shaped slice.
    pub inline fn prefix(self: *const StringBuffer, used: u32) String.ResolvedData {
        std.debug.assert(used <= self.capacity);
        if (self.is_wide) return .{ .utf16 = self.utf16Const()[0..used] };
        return .{ .latin1 = self.latin1Const()[0..used] };
    }
};

/// Total allocation bytes (prefix included) for a buffer of `capacity` code
/// units. Null on overflow.
fn stringBufferAllocSize(is_wide: bool, capacity: usize) ?usize {
    const unit_size: usize = if (is_wide) @sizeOf(u16) else @sizeOf(u8);
    const payload = std.math.mul(usize, unit_size, capacity) catch return null;
    const body = std.math.add(usize, StringBuffer.units_offset, payload) catch return null;
    return std.math.add(usize, gc.string_prefix_size, body) catch return null;
}

/// Allocate and publish an uninitialized tail buffer. TGC S4 spec 2.2: one
/// funnel, block cell under the small-class ceiling and a heap extent above
/// it. The units are left undefined; the caller fills `[0, used)` before any
/// view can name them.
fn createStringBuffer(rt: *JSRuntime, is_wide: bool, capacity: usize) !*StringBuffer {
    if (capacity > max_length) return error.StringTooLong;
    const total = stringBufferAllocSize(is_wide, capacity) orelse return error.OutOfMemory;
    // Same allocation-threshold boundary flat bodies and rope nodes take
    // (TGC S2-f (3)); before the raw carrier pointer is taken.
    rt.collectBeforeObjectAllocation(total);
    const charge = if (gc_block_heap.canAllocCellSize(total))
        gc_block_heap.accountedBodyBytesForRequest(total, gc.string_prefix_size) orelse (total -| gc.string_prefix_size)
    else
        total -| gc.string_prefix_size;
    rt.prepareHeapCharge(charge);
    const cell = try rt.gc.createStorageCell(gc.representation.string_buffer_kind_tag, total);
    const buf: *StringBuffer = @ptrCast(@alignCast(cell.base + gc.string_prefix_size));
    buf.* = .{ .capacity = @intCast(capacity), .is_wide = is_wide };
    rt.gc.addInitializedWithSizeNoFail(@ptrCast(@alignCast(buf)), cell.accounted_bytes);
    return buf;
}

/// Sweep-time return of a condemned `.string_buffer` BLOCK CELL. Pure memory:
/// a buffer owns no edges, no atom entry and no external resource.
fn destroyStringBufferCell(rt: *JSRuntime, header: *gc.Header) void {
    std.debug.assert(gc.Registry.isBlockCellHeader(header));
    const buf: *StringBuffer = @ptrCast(@alignCast(header));
    const total = stringBufferAllocSize(buf.is_wide, buf.capacity).?;
    rt.gc.unpublishStringCell(header, gc_block_heap.accountedBodyBytesForRequest(total, gc.string_prefix_size).?);
    rt.gc.destroyStringCell(buf, total);
}

/// Registry-side size query for a `.string_buffer` carrier, the twin of
/// `accountedAllocationSizeFromHeader`.
pub fn accountedStorageSizeFromHeader(header: *const gc.Header) usize {
    const buf: *const StringBuffer = @ptrCast(@alignCast(header));
    const total = stringBufferAllocSize(buf.is_wide, buf.capacity).?;
    if (gc.Registry.isBlockCellHeader(header)) {
        return gc_block_heap.accountedBodyBytesForRequest(total, gc.string_prefix_size).?;
    }
    return total - gc.string_prefix_size;
}

/// Length of the ASCII run that starts `bytes`, sixteen bytes at a time.
fn asciiRunLen(bytes: []const u8) usize {
    const V = @Vector(16, u8);
    var index: usize = 0;
    while (index + 16 <= bytes.len) : (index += 16) {
        const chunk: V = bytes[index..][0..16].*;
        if (@reduce(.Or, chunk) >= 0x80) break;
    }
    while (index < bytes.len and bytes[index] < 0x80) index += 1;
    return index;
}

pub fn isAsciiBytes(bytes: []const u8) bool {
    // Sixteen bytes at a time: OR them together and test the high bits.
    const V = @Vector(16, u8);
    var index: usize = 0;
    while (index + 16 <= bytes.len) : (index += 16) {
        const chunk: V = bytes[index..][0..16].*;
        if (@reduce(.Or, chunk) >= 0x80) return false;
    }
    for (bytes[index..]) |byte| {
        if (byte >= 0x80) return false;
    }
    return true;
}

/// Faithful storage model aligned with QuickJS `JSString`. A flat string keeps
/// its characters INLINE, laid out immediately after the struct (a flexible
/// array member reached via the `latin1()`/`utf16()`/`bytes()` accessors, like
/// qjs `u.str8[]`/`u.str16[]`). There is no `Data` union and no separate heap
/// buffer for the characters, and a `String` is always flat: deferred
/// concatenation lives in the separate `StringRope` object, whose content
/// materializes into a fresh flat `String` on first read.
pub const String = struct {
    pub const no_atom_id: atom_mod.Atom = atom_mod.Atom.fromRaw(std.math.maxInt(u32));

    /// Length + width word, mirroring QuickJS `JSString`'s first u32 bitfield
    /// `{ len:31, is_wide_char:1 }`. `len` is the inline payload length in code
    /// units. Ropes are a separate `StringRope` object, so this struct is always
    /// a flat string now (no rope discriminant lives here).
    pub const LenMeta = packed struct(u32) {
        len: u31 = 0,
        is_wide: bool = false,
    };

    /// Content-hash word, mirroring QuickJS `JSString`'s second u32 bitfield
    /// `{ hash:30, atom_type:2 }`. Following qjs, `hash == 0` is the "not yet
    /// computed" sentinel: a real hash that lands on 0 is stored as 1. The
    /// `atom_type` bits are unused for now (atom membership is tracked through
    /// `atom_id`); they are reserved to fold that in later.
    pub const HashMeta = packed struct(u32) {
        hash: u30 = 0,
        atom_type: u2 = 0,
    };

    /// Combined `{ len, is_wide }` word (qjs first bitfield).
    len_meta: LenMeta = .{},
    /// Combined `{ hash, atom_type }` word (qjs second bitfield). `hash == 0`
    /// means "not computed yet".
    hash_meta: HashMeta = .{},
    atom_id: atom_mod.Atom = no_atom_id,

    /// Unified collector handle. String-family handles are their body pointer.
    pub inline fn header(self: *const String) *gc.Header {
        return @ptrCast(@alignCast(@constCast(self)));
    }

    pub inline fn fromHeader(hdr: *gc.Header) *String {
        return @ptrCast(@alignCast(hdr));
    }

    /// TGC S4-d spec 2.4: bind a materialized-string back-pointer.
    ///
    /// A DYNAMIC atom id makes this body's death owe the atom-table handshake
    /// (`destroyCellFromHeader` -> `onStringBodyDead`), so the sweep has to
    /// visit the cell: stamp `needs_finalizer`. Predefined and tagged-int ids
    /// are never recycled, the handshake skips them, and such a body stays in
    /// the bitmap-only population. The bit only ever goes on (D-S4-4).
    pub fn bindAtomId(self: *String, rt: *JSRuntime, atom_id: atom_mod.Atom) void {
        self.atom_id = atom_id;
        if (atom_id == no_atom_id or atom_id.isConst() or atom_id.isTaggedInt()) return;
        rt.gc.setNeedsFinalizer(self.header());
    }

    /// The `Metadata` word at the allocation base (`stringPtr - 8`).
    pub inline fn metadata(self: *const String) *gc.Metadata {
        const base: [*]u8 = @ptrCast(@constCast(self));
        return @ptrCast(@alignCast(base - gc.string_prefix_size));
    }

    /// Returns a fresh runtime string. The collector owns it from the moment
    /// it is published; callers keep it alive by rooting, not by counting.
    pub fn createAscii(rt: *JSRuntime, bytes: []const u8) !*String {
        return createLatin1(rt, bytes);
    }

    /// Returns an owned runtime string decoded from UTF-8 into QuickJS-style
    /// 8-bit or 16-bit code-unit storage.
    pub fn createUtf8(rt: *JSRuntime, bytes: []const u8) !*String {
        // ASCII is its own Latin-1 encoding: one check and a copy, instead of
        // a validating scan followed by a per-sequence decode.
        if (isAsciiBytes(bytes)) return createLatin1(rt, bytes);
        const plan = try scanUtf8(bytes);
        if (!plan.wide) {
            const self = try createUninitialized(rt, .latin1, plan.units);
            errdefer destroyFlat(rt, self);
            _ = try decodeUtf8(bytes, self.latin1Mut(), null);
            writeLatin1Terminator(self.latin1Mut());
            return self;
        }

        const self = try createUninitialized(rt, .utf16, plan.units);
        errdefer destroyFlat(rt, self);
        _ = try decodeUtf8(bytes, null, self.utf16Mut());
        return self;
    }

    /// Returns a fresh runtime string decoded from UTF-16 code units, narrowed
    /// to latin1 storage when every unit fits. The collector owns it.
    pub noinline fn createUtf16(rt: *JSRuntime, units: []const u16) !*String {
        var needs_wide = false;
        for (units) |unit| {
            if (unit > 0xff) {
                needs_wide = true;
                break;
            }
        }

        if (!needs_wide) {
            const self = try createUninitialized(rt, .latin1, units.len);
            errdefer destroyFlat(rt, self);
            const out = self.latin1Mut();
            for (units, 0..) |unit, i| out[i] = @intCast(unit);
            writeLatin1Terminator(out);
            return self;
        }

        const self = try createUninitialized(rt, .utf16, units.len);
        errdefer destroyFlat(rt, self);
        @memcpy(self.utf16Mut(), units);
        return self;
    }

    pub fn createUtf16Pair(rt: *JSRuntime, first: u16, second: u16) !*String {
        if (first <= 0xff and second <= 0xff) {
            const self = try createUninitialized(rt, .latin1, 2);
            errdefer destroyFlat(rt, self);
            const out = self.latin1Mut();
            out[0] = @intCast(first);
            out[1] = @intCast(second);
            writeLatin1Terminator(out);
            return self;
        }

        const self = try createUninitialized(rt, .utf16, 2);
        errdefer destroyFlat(rt, self);
        const out = self.utf16Mut();
        out[0] = first;
        out[1] = second;
        return self;
    }

    pub fn createAtomBacked(rt: *JSRuntime, atom_id: atom_mod.Atom) !*String {
        rt.atoms.pinForHost(atom_id);
        defer rt.atoms.unpinForHost(atom_id);
        // Atom-table cache hit: reuse the traced string already materialized
        // for this atom, skipping the UTF-8 decode.
        if (rt.atoms.cachedString(atom_id)) |cached| {
            return cached;
        }
        const name = rt.atoms.name(atom_id) orelse return error.InvalidAtom;
        const self = try createUtf8(rt, name);
        // `cacheString` only binds string-kind atoms: a symbol's
        // description string must not convert back into the symbol atom
        // when later used as a property key.
        rt.atoms.cacheString(rt, atom_id, self);
        return self;
    }

    /// Interns this string's content as a property-key atom and returns its
    /// id. The atom table owns the entry; there is no per-caller reference to
    /// release.
    ///
    /// The atom name uses the same UTF-8/WTF-8 encoding the lexer and the
    /// JSON parser produce, so keys built from runtime strings unify with
    /// keys interned from source text. The string is then bound into the
    /// atom table's weak per-atom string cache (`AtomTable.cacheString`) and
    /// `atom_id` becomes a back-pointer; the reverse direction (`AtomTable.toStringValue`) reuses
    /// the same string with zero conversion.
    pub fn internAtom(self: *String, rt: *JSRuntime) !atom_mod.Atom {
        if (self.atom_id != no_atom_id) return self.atom_id;
        _ = self.contentHash();
        var utf8 = ByteList.empty;
        defer utf8.deinit(rt.nativeAllocator());
        const atom_id = switch (self.resolveData()) {
            .latin1 => |bytes| blk: {
                if (isAsciiBytes(bytes)) break :blk try rt.atoms.internAsciiString(bytes);
                for (bytes) |byte| try unicode.appendUtf8CodePoint(rt.nativeAllocator(), &utf8, byte);
                break :blk try rt.atoms.internString(utf8.items);
            },
            .utf16 => |units| blk: {
                try unicode.appendUtf16UnitsAsUtf8(rt.nativeAllocator(), &utf8, units);
                break :blk try rt.atoms.internString(utf8.items);
            },
        };
        rt.atoms.cacheString(rt, atom_id, self);
        return atom_id;
    }

    /// Create a flat concat result from strings and already-unboxed int32
    /// values (the primitive concat fast path). No user coercion or rope
    /// materialization occurs. Registers the actual writable slots before
    /// allocation; their storage must stay valid for the call. GC may repair
    /// the slots even on OOM. The returned string belongs to the Runtime.
    pub fn createConcatParts(rt: *JSRuntime, parts: []JSValue) !*String {
        const runtime_mod = @import("../runtime.zig");
        const number_format = @import("../libs/number_format.zig");
        const slots = parts;
        const slices = [_]runtime_mod.ValueRootSlice{.{ .mutable = &slots }};
        var frame = runtime_mod.ValueRootFrame{ .slices = &slices };
        frame.activate(rt);
        defer frame.deactivate(rt);

        var total: usize = 0;
        var wide = false;
        var digits: [12]u8 = undefined;
        for (parts) |part| {
            const part_len = if (part.as(.int)) |integer|
                number_format.formatInt32(&digits, integer).len
            else blk: {
                if (!part.isString()) return error.ExpectedString;
                wide = wide or if (part.ropeBody()) |rope| rope.isWide() else asFlat(part).?.isWide();
                break :blk stringValueLenUnchecked(part);
            };
            total = std.math.add(usize, total, part_len) catch return error.StringTooLong;
            if (total > max_length) return error.StringTooLong;
        }
        if (total == 0) return rt.emptyString();
        const self = if (wide)
            try createUninitialized(rt, .utf16, total)
        else
            try createUninitialized(rt, .latin1, total);
        // Allocation above may collect or reenter. Derive all views from
        // updated slots now, including a rope's current cache/tail buffer.
        var borrow = runtime_mod.NoGcScope{};
        borrow.activate(rt);
        defer borrow.deactivate();
        var offset: usize = 0;
        for (parts) |part| {
            if (part.as(.int)) |integer| {
                const data: ResolvedData = .{ .latin1 = number_format.formatInt32(&digits, integer) };
                offset += if (wide) copyResolvedUnits(u16, self.utf16Mut()[offset..], data) else copyResolvedUnits(u8, self.latin1Mut()[offset..], data);
            } else {
                if (wide) copyRopeValueContent(u16, part, self.utf16Mut(), &offset) else copyRopeValueContent(u8, part, self.latin1Mut(), &offset);
            }
        }
        std.debug.assert(offset == total);
        if (!wide) writeLatin1Terminator(self.latin1Mut());
        return self;
    }

    /// A flat Latin-1 string of exactly `total` units written by
    /// `fill(context, out)`. The allocation may collect or move Objects, so
    /// the caller roots its sources and `fill` re-reads them; `fill` runs with
    /// collection forbidden and must write every byte of `out`.
    pub fn createFlatLatin1Filled(
        rt: *JSRuntime,
        total: usize,
        context: anytype,
        comptime fill: fn (@TypeOf(context), []u8) void,
    ) !*String {
        const runtime_mod = @import("../runtime.zig");
        if (total > max_length) return error.StringTooLong;
        const self = try createUninitialized(rt, .latin1, total);
        var borrow = runtime_mod.NoGcScope{};
        borrow.activate(rt);
        defer borrow.deactivate();
        fill(context, self.latin1Mut());
        writeLatin1Terminator(self.latin1Mut());
        return self;
    }

    /// UTF-16 twin of `createFlatLatin1Filled`: `fill` writes every unit of
    /// `out` with collection forbidden; the caller guarantees some unit is
    /// above 0xFF (a wide body never holds only Latin-1 text).
    pub fn createFlatUtf16Filled(
        rt: *JSRuntime,
        total: usize,
        context: anytype,
        comptime fill: fn (@TypeOf(context), []u16) void,
    ) !*String {
        const runtime_mod = @import("../runtime.zig");
        if (total > max_length) return error.StringTooLong;
        const self = try createUninitialized(rt, .utf16, total);
        var borrow = runtime_mod.NoGcScope{};
        borrow.activate(rt);
        defer borrow.deactivate();
        fill(context, self.utf16Mut());
        return self;
    }

    /// `parts[0] ++ parts[1]` for two flat Latin-1 strings: two block copies.
    /// The caller roots both slots; they are re-read after the allocation.
    pub fn createConcatFlatLatin1(rt: *JSRuntime, parts: *const [2]JSValue) !*String {
        const a_len = asFlat(parts[0]).?.len();
        const total = a_len + asFlat(parts[1]).?.len();
        if (total > max_length) return error.StringTooLong;
        const self = try createUninitialized(rt, .latin1, total);
        const out = self.latin1Mut();
        @memcpy(out[0..a_len], asFlat(parts[0]).?.latin1());
        @memcpy(out[a_len..], asFlat(parts[1]).?.latin1());
        writeLatin1Terminator(out);
        return self;
    }

    /// `String.prototype.padStart/padEnd` of a flat Latin-1 source with a
    /// flat Latin-1 filler (`parts` = source, filler; both rooted by the
    /// caller): one allocation of the exact result, the filler written
    /// cyclically into the padding. `target` exceeds the source length and
    /// the filler is non-empty.
    pub fn createPaddedFlatLatin1(rt: *JSRuntime, parts: *const [2]JSValue, target: usize, pad_end: bool) !*String {
        if (target > max_length) return error.StringTooLong;
        const self = try createUninitialized(rt, .latin1, target);
        const out = self.latin1Mut();
        const source = asFlat(parts[0]).?.latin1();
        const filler = asFlat(parts[1]).?.latin1();
        std.debug.assert(source.len < target and filler.len != 0);
        const pad_len = target - source.len;
        const pad = if (pad_end) out[source.len..] else out[0..pad_len];
        var written: usize = 0;
        while (written < pad_len) {
            const chunk = @min(filler.len, pad_len - written);
            @memcpy(pad[written..][0..chunk], filler[0..chunk]);
            written += chunk;
        }
        @memcpy(if (pad_end) out[0..source.len] else out[pad_len..], source);
        writeLatin1Terminator(out);
        return self;
    }

    /// `source[0..start] ++ insert ++ source[start + remove..]` over flat
    /// Latin-1 strings (`parts` = source, insert; both rooted by the caller):
    /// a first-match string replacement in one allocation.
    pub fn createSplicedFlatLatin1(rt: *JSRuntime, parts: *const [2]JSValue, start: usize, remove: usize) !*String {
        const source_len = asFlat(parts[0]).?.len();
        std.debug.assert(start + remove <= source_len);
        const total = source_len - remove + asFlat(parts[1]).?.len();
        if (total > max_length) return error.StringTooLong;
        const self = try createUninitialized(rt, .latin1, total);
        const out = self.latin1Mut();
        const source = asFlat(parts[0]).?.latin1();
        const insert = asFlat(parts[1]).?.latin1();
        @memcpy(out[0..start], source[0..start]);
        @memcpy(out[start..][0..insert.len], insert);
        @memcpy(out[start + insert.len ..], source[start + remove ..]);
        writeLatin1Terminator(out);
        return self;
    }

    /// First index of `needle` in the Latin-1 bytes `haystack` at or after
    /// `from`. A short needle is found by a vector scan for its first byte and
    /// a tail compare: `std.mem.indexOfPos` tests every position of a needle
    /// of four bytes or fewer one `eql` call at a time, which is what a
    /// `split(" ")` or `replaceAll("the", ...)` over a paragraph spends its
    /// time in. Longer needles keep the standard library's Boyer-Moore-
    /// Horspool, whose skip table bounds a repetitive haystack.
    pub fn indexOfLatin1(haystack: []const u8, needle: []const u8, from: usize) ?usize {
        if (needle.len == 0) return if (from <= haystack.len) from else null;
        if (needle.len > 16) return std.mem.indexOfPos(u8, haystack, from, needle);
        if (haystack.len < needle.len) return null;
        // Only positions a whole needle fits at can start a match.
        const starts = haystack[0 .. haystack.len - needle.len + 1];
        const first = needle[0];
        var position = from;
        while (position < starts.len) {
            // `split` and `replaceAll` search again from just past the last
            // hit, so the next one is usually a few bytes away: probe a short
            // prefix before paying the vector scan's setup.
            const probe_end = @min(starts.len, position + 16);
            const candidate = while (position < probe_end) : (position += 1) {
                if (starts[position] == first) break position;
            } else std.mem.indexOfScalarPos(u8, starts, position, first) orelse return null;
            if (std.mem.eql(u8, haystack[candidate + 1 ..][0 .. needle.len - 1], needle[1..])) return candidate;
            position = candidate + 1;
        }
        return null;
    }

    /// Non-overlapping occurrences of the non-empty `needle` in `haystack`,
    /// as `std.mem.count` counts them.
    pub fn countLatin1(haystack: []const u8, needle: []const u8) usize {
        std.debug.assert(needle.len != 0);
        var count: usize = 0;
        var position: usize = 0;
        while (indexOfLatin1(haystack, needle, position)) |at| {
            count += 1;
            position = at + needle.len;
        }
        return count;
    }

    /// `replaceAll` of a non-empty `pattern` over flat Latin-1 strings
    /// (`parts` = source, pattern, insert; all rooted by the caller), with
    /// `count` known non-overlapping left-to-right matches: one allocation.
    pub fn createReplacedAllFlatLatin1(rt: *JSRuntime, parts: *const [3]JSValue, count: usize) !*String {
        const source_len = asFlat(parts[0]).?.len();
        const pattern_len = asFlat(parts[1]).?.len();
        const insert_len = asFlat(parts[2]).?.len();
        std.debug.assert(pattern_len != 0 and count * pattern_len <= source_len);
        const total = std.math.add(usize, source_len - count * pattern_len, std.math.mul(usize, count, insert_len) catch return error.StringTooLong) catch return error.StringTooLong;
        if (total > max_length) return error.StringTooLong;
        const self = try createUninitialized(rt, .latin1, total);
        const out = self.latin1Mut();
        const source = asFlat(parts[0]).?.latin1();
        const pattern = asFlat(parts[1]).?.latin1();
        const insert = asFlat(parts[2]).?.latin1();
        var read: usize = 0;
        var write: usize = 0;
        for (0..count) |_| {
            const at = indexOfLatin1(source, pattern, read).?;
            @memcpy(out[write..][0 .. at - read], source[read..at]);
            write += at - read;
            @memcpy(out[write..][0..insert.len], insert);
            write += insert.len;
            read = at + pattern.len;
        }
        @memcpy(out[write..], source[read..]);
        writeLatin1Terminator(out);
        return self;
    }

    /// `String.prototype.repeat` of a flat Latin-1 string (rooted by the
    /// caller) into `total = len * count` units: one allocation, the copied
    /// prefix doubled until full.
    pub fn createRepeatedFlatLatin1(rt: *JSRuntime, unit: *const JSValue, total: usize) !*String {
        if (total > max_length) return error.StringTooLong;
        const self = try createUninitialized(rt, .latin1, total);
        const out = self.latin1Mut();
        const source = asFlat(unit.*).?.latin1();
        std.debug.assert(source.len != 0 and total % source.len == 0);
        @memcpy(out[0..source.len], source);
        var filled = source.len;
        while (filled < total) {
            const chunk = @min(filled, total - filled);
            @memcpy(out[filled..][0..chunk], out[0..chunk]);
            filled += chunk;
        }
        writeLatin1Terminator(out);
        return self;
    }

    /// Append caller-owned native ASCII storage without borrowing heap data
    /// across allocation. The source may be flat, cached, or a rope tree.
    pub fn createValueAsciiSuffix(rt: *JSRuntime, input: JSValue, suffix: []const u8) !*String {
        if (!input.isString()) return error.TypeError;
        std.debug.assert(isAsciiBytes(suffix));
        const runtime_mod = @import("../runtime.zig");
        var values = [_]JSValue{input};
        const slots: []JSValue = &values;
        const slices = [_]runtime_mod.ValueRootSlice{.{ .mutable = &slots }};
        var roots = runtime_mod.ValueRootFrame{ .slices = &slices };
        roots.activate(rt);
        defer roots.deactivate(rt);
        const source_len = stringValueLenUnchecked(input);
        const total = std.math.add(usize, source_len, suffix.len) catch return error.StringTooLong;
        const wide = if (input.ropeBody()) |rope| rope.isWide() else asFlat(input).?.isWide();
        const self = if (wide) try createUninitialized(rt, .utf16, total) else try createUninitialized(rt, .latin1, total);
        var borrow = runtime_mod.NoGcScope{};
        borrow.activate(rt);
        defer borrow.deactivate();
        var offset: usize = 0;
        if (wide) {
            copyRopeValueContent(u16, values[0], self.utf16Mut(), &offset);
            for (suffix, source_len..) |byte, index| self.utf16Mut()[index] = byte;
        } else {
            copyRopeValueContent(u8, values[0], self.latin1Mut(), &offset);
            @memcpy(self.latin1Mut()[source_len..], suffix);
            writeLatin1Terminator(self.latin1Mut());
        }
        std.debug.assert(offset == source_len);
        return self;
    }

    pub fn createLatin1(rt: *JSRuntime, bytes: []const u8) !*String {
        const self = try createUninitialized(rt, .latin1, bytes.len);
        errdefer destroyFlat(rt, self);
        @memcpy(self.latin1Mut(), bytes);
        writeLatin1Terminator(self.latin1Mut());
        return self;
    }

    /// Case-map an ASCII string value directly into the final narrow result.
    /// Registers the source and rederives its leaves after allocation; ropes
    /// need not materialize. Non-ASCII input returns null without allocating.
    /// Code units `createValueAsciiCaseMapped` maps between interrupt polls.
    const ascii_case_slice = 1 << 16;

    /// `out` = `source` with the ASCII letters in the 26 code points from
    /// `range_start` switched to the other case, which differs in bit 5
    /// alone. Every byte of `source` is ASCII. (Explicit vectors: inlined
    /// into its caller the plain loop was only unrolled.)
    inline fn flipAsciiCase(source: []const u8, out: []u8, range_start: u8) void {
        const Block = @Vector(16, u8);
        var index: usize = 0;
        while (index + 16 <= source.len) : (index += 16) {
            const block: Block = source[index..][0..16].*;
            const letters = (block -% @as(Block, @splat(range_start))) < @as(Block, @splat(26));
            out[index..][0..16].* = block ^ @select(u8, letters, @as(Block, @splat(0x20)), @as(Block, @splat(0)));
        }
        for (source[index..], out[index..]) |byte, *dest| dest.* = byte ^ (@as(u8, @intFromBool(byte -% range_start < 26)) << 5);
    }

    pub fn createValueAsciiCaseMapped(rt: *JSRuntime, input: JSValue, mode: enum { lower, upper }) !?*String {
        if (!input.isString()) return error.TypeError;
        const runtime_mod = @import("../runtime.zig");
        var values = [_]JSValue{input};
        const slots: []JSValue = &values;
        const slices = [_]runtime_mod.ValueRootSlice{.{ .mutable = &slots }};
        var roots = runtime_mod.ValueRootFrame{ .slices = &slices };
        roots.activate(rt);
        defer roots.deactivate(rt);
        // A flat Latin-1 body within one polling slice: map its bytes
        // directly. The rooted body does not move, so the borrow survives
        // the allocation.
        if (asFlat(values[0])) |flat| {
            if (flat.borrowLatin1()) |bytes| {
                if (bytes.len <= ascii_case_slice) {
                    if (!isAsciiBytes(bytes)) return null;
                    const self = try createUninitialized(rt, .latin1, bytes.len);
                    const out = self.latin1Mut();
                    const source = flat.borrowLatin1().?;
                    flipAsciiCase(source, out, if (mode == .lower) 'A' else 'a');
                    writeLatin1Terminator(out);
                    try rt.interrupt.pollNativeBulkWork(bytes.len);
                    return self;
                }
            }
        }
        const length = stringValueLenUnchecked(input);
        {
            var borrow = runtime_mod.NoGcScope{};
            borrow.activate(rt);
            defer borrow.deactivate();
            // Both passes go in slices that poll the interrupt handler.
            var iterator = StringRangeIterator.init(values[0], 0, length);
            while (iterator.next()) |data| switch (data) {
                inline else => |units| {
                    var rest = units;
                    while (rest.len != 0) {
                        const slice = rest[0..@min(rest.len, ascii_case_slice)];
                        for (slice) |unit| if (unit >= 0x80) return null;
                        try rt.interrupt.pollNativeBulkWork(slice.len);
                        rest = rest[slice.len..];
                    }
                },
            };
        }
        const self = try createUninitialized(rt, .latin1, length);
        var borrow = runtime_mod.NoGcScope{};
        borrow.activate(rt);
        defer borrow.deactivate();
        var iterator = StringRangeIterator.init(values[0], 0, length);
        const out = self.latin1Mut();
        var offset: usize = 0;
        while (iterator.next()) |data| switch (data) {
            inline else => |units| {
                var rest = units;
                while (rest.len != 0) {
                    const slice = rest[0..@min(rest.len, ascii_case_slice)];
                    for (slice) |unit| {
                        const byte: u8 = @intCast(unit);
                        out[offset] = switch (mode) {
                            .lower => unicode.toLowerAscii(byte),
                            .upper => unicode.toUpperAscii(byte),
                        };
                        offset += 1;
                    }
                    try rt.interrupt.pollNativeBulkWork(slice.len);
                    rest = rest[slice.len..];
                }
            },
        };
        std.debug.assert(offset == length);
        writeLatin1Terminator(out);
        return self;
    }

    /// QuickJS `JS_STRING_ROPE_SHORT_LEN`: a short RHS is merged into a rope's
    /// short right leaf before another wrapper node is introduced.
    pub const rope_short_len: usize = 512;
    /// QuickJS `JS_STRING_ROPE_SHORT2_LEN`: two flat strings stay flat while
    /// the LHS is at most this long and the RHS is short.
    pub const rope_short2_len: usize = 8192;
    /// QuickJS `JS_STRING_ROPE_MAX_DEPTH`: deeper trees are rebuilt with the
    /// Fibonacci-bucket rope balancing algorithm.
    pub const rope_max_depth: u8 = 60;

    /// TGC S2-i: the LHS length at which `a + b` stops producing a fresh flat
    /// body and starts an extensible tail buffer instead.
    ///
    /// Below it the flat copy is the cheaper answer -- a short result usually
    /// becomes a property key or a comparand next, and a dependent view has
    /// to flatten (one copy plus one allocation) before it can be either. At
    /// and above it the quadratic term of `s = s + x` dominates: the flat arm
    /// re-copies the whole accumulator on every append, which is 97.9% of
    /// pdfjs's memcpy time (spec 7.11).
    ///
    /// 512 was measured, not assumed (ReleaseFast, fixed-work, CPU 15):
    /// 128 gave pdfjs 2.53 s but regexp maxrss 139 MB against a 106 MB
    /// baseline; 2048 gave regexp 95 MB but pdfjs 2.62 s. 512 with the 1.5x
    /// seed capacity below holds pdfjs at 2.55 s and regexp at ~103 MB.
    pub const tail_buffer_seed_len: usize = 512;

    /// Smallest tail buffer worth allocating, in code units.
    pub const tail_buffer_min_capacity: usize = 64;

    /// Creates a rope deferring the concatenation of `left ++ right`. Returns a
    /// STANDALONE `*StringRope` (the caller emits its `Tag.string_rope` value via
    /// `node.value()`). Content materializes lazily on first read.
    /// `left`/`right` are `*String`/`*StringRope` handles supplied as-is by the
    /// concat machinery; the rope stores them as traced `JSValue` edges.
    pub fn createRope(rt: *JSRuntime, left: JSValue, right: JSValue) !*StringRope {
        // QJS classifies each operand once, collecting len/width/depth from
        // the same branch before allocating. Do not repeat ropeBody/raw-body
        // tag decoding independently for all three fields.
        const left_info = stringValueInfo(left);
        const right_info = stringValueInfo(right);
        return createRopeNode(rt, left, right, left_info, right_info);
    }

    /// Creates a rope and applies the same depth cap and Fibonacci-bucket
    /// rebalance as QuickJS `js_new_string_rope`. The inputs are borrowed; the
    /// returned value owns its complete tree.
    pub fn createBalancedRope(rt: *JSRuntime, left: JSValue, right: JSValue) !JSValue {
        const node = try createRope(rt, left, right);
        const rope_value = node.value();
        if (node.depth <= rope_max_depth) return rope_value;

        return rebalanceRope(rt, rope_value);
    }

    /// Content hash accessor (qjs `JSString.hash`). Computes on first demand;
    /// the raw stored value uses `0` as the "not computed" sentinel.
    pub fn contentHash(self: *const String) u32 {
        // Follow qjs `js_string_compute_hash`: a stored hash of 0 means "not
        // computed yet"; a freshly computed 0 is bumped to 1 so it never
        // collides with the sentinel.
        if (self.hash_meta.hash == 0) {
            const mutable = @constCast(self);
            mutable.hash_meta.hash = foldHash30(switch (self.resolveData()) {
                .latin1 => |bytes| hashLatin1(bytes, 0),
                .utf16 => |units| hashUtf16(units, 0),
            });
        }
        return self.hash_meta.hash;
    }

    pub fn value(self: *String) JSValue {
        return JSValue.string(self.header());
    }

    pub fn len(self: *const String) usize {
        return self.len_meta.len;
    }

    pub fn isWide(self: *const String) bool {
        return self.len_meta.is_wide;
    }

    /// Inline character pointer, computed from the byte immediately after the
    /// struct (QuickJS `u.str8`/`u.str16`). Only valid for a flat string.
    pub inline fn inlineBytesPtr(self: *const String) [*]const u8 {
        const base: [*]const u8 = @ptrCast(self);
        return base + payload_offset;
    }
    inline fn inlineBytesPtrMut(self: *String) [*]u8 {
        const base: [*]u8 = @ptrCast(self);
        return base + payload_offset;
    }

    pub fn latin1(self: *const String) []const u8 {
        std.debug.assert(!self.len_meta.is_wide);
        return self.inlineBytesPtr()[0..self.len_meta.len];
    }
    pub fn utf16(self: *const String) []const u16 {
        std.debug.assert(self.len_meta.is_wide);
        const units: [*]const u16 = @ptrCast(@alignCast(self.inlineBytesPtr()));
        return units[0..self.len_meta.len];
    }
    fn latin1Mut(self: *String) []u8 {
        return self.inlineBytesPtrMut()[0..self.len_meta.len];
    }
    fn utf16Mut(self: *String) []u16 {
        const units: [*]u16 = @ptrCast(@alignCast(self.inlineBytesPtrMut()));
        return units[0..self.len_meta.len];
    }

    pub fn eqlBytes(self: *const String, bytes: []const u8) bool {
        return switch (self.resolveData()) {
            .latin1 => |lat| std.mem.eql(u8, lat, bytes),
            .utf16 => |u16s| eqlUtf16Latin1(u16s, bytes),
        };
    }

    pub fn eqlString(self: *const String, other: *const String) bool {
        return compare(self, other) == 0;
    }

    pub fn compare(self: *const String, other: *const String) i32 {
        if (self.atom_id != no_atom_id and other.atom_id != no_atom_id) {
            if (self.atom_id == other.atom_id) return 0;
        }
        return compareResolved(self.resolveData(), other.resolveData());
    }

    pub const ResolvedData = union(enum) {
        latin1: []const u8,
        utf16: []const u16,

        /// Copy into a destination of the same width or widen Latin-1 into UTF-16.
        pub inline fn copyTo(self: ResolvedData, out: anytype) usize {
            if (@TypeOf(out) == []u8) {
                const bytes = self.latin1;
                @memcpy(out[0..bytes.len], bytes);
                return bytes.len;
            }
            switch (self) {
                .latin1 => |bytes| {
                    for (out[0..bytes.len], bytes) |*unit, byte| unit.* = byte;
                    return bytes.len;
                },
                .utf16 => |units| {
                    @memcpy(out[0..units.len], units);
                    return units.len;
                },
            }
        }

        pub fn len(self: ResolvedData) usize {
            return switch (self) {
                .latin1 => |bytes| bytes.len,
                .utf16 => |units| units.len,
            };
        }
    };

    pub fn resolveData(self: *const String) ResolvedData {
        if (self.len_meta.is_wide) return .{ .utf16 = self.utf16() };
        return .{ .latin1 = self.latin1() };
    }

    pub fn borrowLatin1(self: *const String) ?[]const u8 {
        if (self.len_meta.is_wide) return null;
        return self.latin1();
    }

    pub fn codeUnitAt(self: *const String, index: usize) u16 {
        const resolved = self.resolveData();
        return switch (resolved) {
            .latin1 => |bytes| bytes[index],
            .utf16 => |units| units[index],
        };
    }

    /// Eager substring copy (QuickJS `js_sub_string`): produces a fresh
    /// exact-size flat string holding `parent[start..start+slice_len]`. There
    /// is no zero-copy view anymore, so the parent is never retained by the
    /// result.
    pub fn createSlice(rt: *JSRuntime, parent: *String, start: usize, slice_len: usize) !*String {
        return createValueSlice(rt, parent.value(), start, slice_len);
    }

    /// Eager flat copy from a string-or-rope value. The range must be within
    /// the input's code-unit length. Registers its own mutable source slot;
    /// no leaf borrow crosses result allocation. Does not materialize ropes.
    pub fn createValueSlice(rt: *JSRuntime, source_value: JSValue, start: usize, slice_len: usize) !*String {
        const runtime_mod = @import("../runtime.zig");
        std.debug.assert(source_value.isString());
        std.debug.assert(start <= stringValueLenUnchecked(source_value));
        std.debug.assert(slice_len <= stringValueLenUnchecked(source_value) - start);
        var source = [_]JSValue{source_value};
        const slots: []JSValue = &source;
        const slices = [_]runtime_mod.ValueRootSlice{.{ .mutable = &slots }};
        var frame = runtime_mod.ValueRootFrame{ .slices = &slices };
        frame.activate(rt);
        defer frame.deactivate(rt);

        // The common substring: a flat Latin-1 parent. One block copy, with
        // the parent re-read through its root after the allocation.
        if (asFlat(source[0])) |flat| {
            if (!flat.isWide()) {
                const self = try createUninitialized(rt, .latin1, slice_len);
                const out = self.latin1Mut();
                @memcpy(out, asFlat(source[0]).?.latin1()[start..][0..slice_len]);
                writeLatin1Terminator(out);
                return self;
            }
        }

        var wide = false;
        {
            var borrow = runtime_mod.NoGcScope{};
            borrow.activate(rt);
            defer borrow.deactivate();
            const may_be_wide = if (source[0].ropeBody()) |rope| rope.isWide() else asFlat(source[0]).?.isWide();
            if (may_be_wide) {
                var iterator = StringRangeIterator.init(source[0], start, slice_len);
                scan: while (iterator.next()) |data| switch (data) {
                    .latin1 => {},
                    .utf16 => |units| for (units) |unit| {
                        if (unit > 0xff) {
                            wide = true;
                            break :scan;
                        }
                    },
                };
            }
        }
        const self = if (wide)
            try createUninitialized(rt, .utf16, slice_len)
        else
            try createUninitialized(rt, .latin1, slice_len);
        var borrow = runtime_mod.NoGcScope{};
        borrow.activate(rt);
        defer borrow.deactivate();
        var iterator = StringRangeIterator.init(source[0], start, slice_len);
        var offset: usize = 0;
        while (iterator.next()) |data| {
            if (wide) {
                offset += copyResolvedUnits(u16, self.utf16Mut()[offset..], data);
            } else {
                const out = self.latin1Mut()[offset..];
                switch (data) {
                    .latin1 => |bytes| @memcpy(out[0..bytes.len], bytes),
                    .utf16 => |units| for (units, 0..) |unit, index| {
                        // The pre-allocation scan proved this immutable range
                        // fits Latin1, even when the parent has wide leaves.
                        out[index] = @intCast(unit);
                    },
                }
                offset += data.len();
            }
        }
        std.debug.assert(offset == slice_len);
        if (!wide) writeLatin1Terminator(self.latin1Mut());
        return self;
    }

    const StorageTag = enum { latin1, utf16 };

    fn createUninitialized(rt: *JSRuntime, comptime tag: StorageTag, unit_count: usize) !*String {
        // Central allocation cap (qjs js_alloc_string / string_buffer_realloc,
        // quickjs.c): every flat creator funnels through here, so this one
        // compare bounds all string construction.
        if (unit_count > max_length) return error.StringTooLong;
        const inline_layout = inlineAllocationLayout(tag, unit_count) orelse return error.OutOfMemory;
        // TGC S2-f (3): flat string bodies are collector carriers now, so
        // string churn has to cross the same allocation-threshold boundary
        // object construction does. qjs could skip it (`js_alloc_string` is
        // plain malloc + refcount, and `js_trigger_gc` fires only from
        // `JS_NewObjectFromShape`), but under the tracer a pure string loop
        // would otherwise allocate without bound: 380k x 320B leaves
        // `young_count` at 380k and `collections` at zero. Level-triggered,
        // one compare on the fast path, cold tail otherwise. It must precede
        // every raw carrier pointer this function takes.
        rt.collectBeforeObjectAllocation(inline_layout.total_size);
        // Reserve the eight-byte Metadata prefix ahead of the struct so
        // `String` itself stays exactly 12B (qjs `JSString`). The block base
        // is 8-aligned (Metadata), so the struct at `base + 8` keeps `String`'s
        // 4-byte alignment and the inline char FAM stays u16-aligned. The
        // prefix carries collector metadata.
        var accounted: usize = undefined;
        if (try rt.gc.createStringCellAccounted(gc.representation.string_kind_tag, inline_layout.total_size, &accounted)) |base| {
            const self: *String = @ptrCast(@alignCast(base + gc.string_prefix_size));
            self.* = .{
                .len_meta = .{ .len = @intCast(unit_count), .is_wide = (tag == .utf16) },
                .hash_meta = .{},
                .atom_id = no_atom_id,
            };
            rt.gc.addInitializedWithSizeNoFail(@ptrCast(@alignCast(self)), accounted);
            return self;
        }
        // Extent route (spec §5.7): over the cell ceiling the body lives in a
        // medium page run / large mapping of the same heap.
        const bytes = try rt.gc.createStringExtent(inline_layout.total_size);
        const self: *String = @ptrCast(@alignCast(bytes.ptr + gc.string_prefix_size));
        self.* = .{
            .len_meta = .{ .len = @intCast(unit_count), .is_wide = (tag == .utf16) },
            .hash_meta = .{},
            .atom_id = no_atom_id,
        };
        rt.gc.addInitializedWithSizeNoFail(@ptrCast(@alignCast(self)), inline_layout.total_size - gc.string_prefix_size);
        return self;
    }

    fn destroyFlat(rt: *JSRuntime, self: *String) void {
        const tag: StorageTag = if (self.len_meta.is_wide) .utf16 else .latin1;
        const inline_layout = switch (tag) {
            .latin1 => inlineAllocationLayout(.latin1, self.len_meta.len).?,
            .utf16 => inlineAllocationLayout(.utf16, self.len_meta.len).?,
        };
        if (gc.Registry.isBlockCellHeader(@ptrCast(@alignCast(self)))) {
            rt.gc.destroyStringCell(self, inline_layout.total_size);
            return;
        }
        std.debug.assert(self.metadata().alloc_info.standalone);
        rt.gc.destroyStringExtent(self, inline_layout.total_size);
    }
};

/// Byte offset from a flat `String` header to its inline character payload.
/// latin1 (u8) and utf16 (u16) share the same offset because `String`'s
/// alignment already covers u16.
const payload_offset: usize = std.mem.alignForward(usize, @sizeOf(String), @alignOf(u16));

comptime {
    // The u16 payload must be reachable at a u16-aligned address so `utf16()`
    // can `@alignCast` safely.
    std.debug.assert(payload_offset % @alignOf(u16) == 0);
    // The flat `String` prefix is a multiple of `@alignOf(String)`, so the
    // struct at `base + prefix` keeps `String`'s alignment (and thus the u16
    // FAM stays aligned). Guard the invariant the layout math relies on.
    std.debug.assert(gc.string_prefix_size % @alignOf(String) == 0);
    std.debug.assert(gc.string_prefix_size == @sizeOf(gc.Metadata));
    std.debug.assert(@sizeOf(String) == 12);
    std.debug.assert(@alignOf(String) == 4);
    std.debug.assert(@offsetOf(String, "len_meta") == 0);
    std.debug.assert(@offsetOf(String, "hash_meta") == 4);
    std.debug.assert(@offsetOf(String, "atom_id") == 8);
}

fn compareResolved(a: String.ResolvedData, b: String.ResolvedData) i32 {
    return switch (a) {
        .latin1 => |a_bytes| switch (b) {
            .latin1 => |b_bytes| compareSameWidth(u8, a_bytes, b_bytes),
            .utf16 => |b_units| compareLatin1Utf16(a_bytes, b_units),
        },
        .utf16 => |a_units| switch (b) {
            .latin1 => |b_bytes| compareUtf16Latin1(a_units, b_bytes),
            .utf16 => |b_units| compareSameWidth(u16, a_units, b_units),
        },
    };
}

fn compareSameWidth(comptime T: type, a: []const T, b: []const T) i32 {
    if (a.len == b.len and std.mem.eql(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b))) return 0;
    return orderToI32(std.mem.order(T, a, b));
}

fn compareLatin1Utf16(a: []const u8, b: []const u16) i32 {
    const shared_len = @min(a.len, b.len);
    var i: usize = 0;
    while (i < shared_len) : (i += 1) {
        const a_unit: u16 = a[i];
        const b_unit = b[i];
        if (a_unit < b_unit) return -1;
        if (a_unit > b_unit) return 1;
    }
    return compareLength(a.len, b.len);
}

fn compareUtf16Latin1(a: []const u16, b: []const u8) i32 {
    const shared_len = @min(a.len, b.len);
    for (0..shared_len) |i| {
        const a_unit = a[i];
        const b_unit: u16 = b[i];
        if (a_unit < b_unit) return -1;
        if (a_unit > b_unit) return 1;
    }
    return compareLength(a.len, b.len);
}

fn compareLength(a_len: usize, b_len: usize) i32 {
    if (a_len < b_len) return -1;
    if (a_len > b_len) return 1;
    return 0;
}

fn orderToI32(order: std.math.Order) i32 {
    return switch (order) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

/// True length in code units of a string-or-rope value.
pub fn stringValueLen(value: JSValue) usize {
    if (!value.isString()) return 0;
    return stringValueLenUnchecked(value);
}

/// QJS `string_rope_get_len` precondition: `value` is a string or rope.
pub inline fn stringValueLenUnchecked(value: JSValue) usize {
    const tag = value.tagOf();
    const header = value.stringHeaderAssumeStringLike();
    if (tag == ValueTag.string_rope) return StringRope.fromHeader(header).len_();
    std.debug.assert(tag == ValueTag.string);
    return String.fromHeader(header).len();
}

/// Fixed-stack, allocation-free traversal of a string-or-rope value. This is
/// the zjs analogue of QJS `JSStringRopeIter`: flat leaf slices are returned in
/// code-unit order without materializing the rope.
pub const StringValueIterator = struct {
    current: ?JSValue,
    nodes: [rope_iterator_stack_capacity]*const StringRope = undefined,
    stack_len: usize = 0,

    pub fn init(value: JSValue) StringValueIterator {
        std.debug.assert(value.isString());
        return .{ .current = value };
    }

    pub fn next(self: *StringValueIterator) ?String.ResolvedData {
        while (true) {
            if (self.current) |value| {
                self.current = null;
                if (value.asStringBodyRaw()) |flat| {
                    const resolved = flat.resolveData();
                    if (resolved.len() != 0) return resolved;
                    continue;
                }

                const node = value.ropeBody() orelse return null;
                if (node.flatString()) |flat| {
                    const resolved = flat.resolveData();
                    if (resolved.len() != 0) return resolved;
                    continue;
                }
                // TGC S2-i: a dependent view is a leaf over the shared tail
                // buffer; descending into `left`/`right` would read undefined
                // values.
                if (node.bufferView()) |view| {
                    if (view.len() != 0) return view;
                    continue;
                }

                std.debug.assert(self.stack_len < self.nodes.len);
                self.nodes[self.stack_len] = node;
                self.stack_len += 1;
                self.current = node.left;
                continue;
            }

            if (self.stack_len == 0) return null;
            const top = self.stack_len - 1;
            const node = self.nodes[top];
            self.stack_len = top;
            self.current = node.right;
        }
    }
};

const rope_iterator_stack_capacity: usize = String.rope_max_depth;

/// Borrowed chunks restricted to a valid code-unit range. Consume entirely
/// inside a no-GC window; restart from the rooted value after allocation.
const StringRangeIterator = struct {
    iterator: StringValueIterator,
    skip: usize,
    remaining: usize,

    fn init(value: JSValue, start: usize, count: usize) StringRangeIterator {
        return .{ .iterator = StringValueIterator.init(value), .skip = start, .remaining = count };
    }

    fn next(self: *StringRangeIterator) ?String.ResolvedData {
        if (self.remaining == 0) return null;
        while (self.iterator.next()) |data| {
            if (self.skip >= data.len()) {
                self.skip -= data.len();
                continue;
            }
            const start = self.skip;
            const count = @min(self.remaining, data.len() - start);
            self.skip = 0;
            self.remaining -= count;
            return switch (data) {
                .latin1 => |bytes| .{ .latin1 = bytes[start..][0..count] },
                .utf16 => |units| .{ .utf16 = units[start..][0..count] },
            };
        }
        unreachable; // The caller supplied a range within the immutable value.
    }
};

/// QJS `string_rope_get`: return one UTF-16 code unit without flattening.
fn stringValueCodeUnitAt(value: JSValue, index: usize) ?u16 {
    if (!value.isString() or index >= stringValueLen(value)) return null;
    return stringValueCodeUnitAtUnchecked(value, index);
}

/// QJS `string_rope_get` precondition: `value` is a string/rope and `index` is
/// in range. Callers that already checked length avoid repeating optional/tag
/// validation on every character access.
pub fn stringValueCodeUnitAtUnchecked(value: JSValue, index: usize) u16 {
    var current = value;
    var relative = index;
    while (true) {
        const tag = current.tagOf();
        const header = current.stringHeaderAssumeStringLike();
        if (tag == ValueTag.string) return String.fromHeader(header).codeUnitAt(relative);
        std.debug.assert(tag == ValueTag.string_rope);

        const node = StringRope.fromHeader(header);
        if (node.flatString()) |flat| return flat.codeUnitAt(relative);
        if (node.bufferView()) |view| return switch (view) {
            .latin1 => |bytes| bytes[relative],
            .utf16 => |units| units[relative],
        };

        const left_len = stringValueLenUnchecked(node.left);
        if (relative < left_len) {
            current = node.left;
            continue;
        }
        relative -= left_len;
        current = node.right;
    }
}

/// QJS `js_string_eq`: length test, pointer identity, then
/// one body comparison through `js_string_memcmp`.
///
/// Flat strings only. qjs's inline OP_CMP_EQ / OP_CMP_STRICT_EQ arms fire on
/// `JS_TAG_STRING`, and a rope carries the distinct `JS_TAG_STRING_ROPE`, so
/// ropes never reach `js_string_eq` from the dispatch loop. That restriction
/// keeps this allocation-, iterator- and frame-free. Rope equality goes
/// through `stringValuesEqual`, which compares lengths before opening a
/// `StringValueIterator` pair; the flat path bypasses that walk.
pub fn flatStringsEq(a: *const String, b: *const String) bool {
    return flatStringsEqNear(a, b) orelse flatStringsEqMixedWidth(a, b);
}

/// qjs `js_string_eq` for a same-width flat pair:
/// length, pointer identity, then one body scan. Returns `null` when the
/// encodings differ so the caller can keep the framed mixed-width helper
/// (qjs `js_string_memcmp` 4586-4599) off the leftover leaf.
pub inline fn flatStringsEqNear(a: *const String, b: *const String) ?bool {
    if (a.len_meta.len != b.len_meta.len) return false; // qjs:4607
    if (a == b) return true; // qjs:4609
    if (a.len_meta.is_wide != b.len_meta.is_wide) return null;
    // Same-width scan in place of `memcmp` / `memcmp16`.
    // A libcall here would open a frame on the leftover mixed leaf (硬门 #9).
    const n: u32 = a.len_meta.len;
    const pa = a.inlineBytesPtr();
    const pb = b.inlineBytesPtr();
    var i: u32 = 0;
    if (a.len_meta.is_wide) {
        const ua: [*]const u16 = @ptrCast(@alignCast(pa));
        const ub: [*]const u16 = @ptrCast(@alignCast(pb));
        while (i < n) : (i += 1) {
            if (ua[i] != ub[i]) return false;
        }
        return true;
    }
    // Sixteen bytes per step, still without a call.
    const V = @Vector(16, u8);
    while (i + 16 <= n) : (i += 16) {
        const left: V = pa[i..][0..16].*;
        const right: V = pb[i..][0..16].*;
        if (@reduce(.Or, left != right)) return false;
    }
    while (i < n) : (i += 1) {
        if (pa[i] != pb[i]) return false;
    }
    return true;
}

fn flatStringsEqMixedWidth(a: *const String, b: *const String) bool {
    const narrow = if (a.len_meta.is_wide) b else a;
    const wide = if (a.len_meta.is_wide) a else b;
    for (narrow.latin1(), wide.utf16()) |unit_n, unit_w| {
        if (unit_n != unit_w) return false;
    }
    return true;
}

/// String equality. Non-strings are unequal. Different lengths return false
/// before the leaf walk that ordering uses to report the same mismatch.
pub fn stringValuesEqual(a: JSValue, b: JSValue) bool {
    if (!a.isString() or !b.isString()) return false;
    if (a.same(b)) return true;
    // Two flat bodies need no leaf iterator: one length test and one scan.
    if (asFlat(a)) |flat_a| {
        if (asFlat(b)) |flat_b| return flatStringsEq(flat_a, flat_b);
    }
    if (stringValueLen(a) != stringValueLen(b)) return false;
    return (compareStringValues(a, b) orelse 1) == 0;
}

/// QJS `js_string_rope_compare`: compare flat and rope strings a leaf chunk at
/// a time. Returns null when either value is not a string.
/// Byte order of two Latin-1 bodies, sixteen bytes at a time up to the
/// first difference (`std.mem.order` compares one element per step).
fn orderLatin1(a: []const u8, b: []const u8) i32 {
    const common = @min(a.len, b.len);
    const V = @Vector(16, u8);
    var index: usize = 0;
    while (index + 16 <= common) : (index += 16) {
        const left: V = a[index..][0..16].*;
        const right: V = b[index..][0..16].*;
        if (@reduce(.Or, left != right)) break;
    }
    // Big-endian words order like their bytes; once eight bytes remain, the
    // last word overlaps already-equal bytes and decides the tail.
    if (common >= 8) {
        while (true) {
            if (index + 8 > common) index = common - 8;
            const left = std.mem.readInt(u64, a[index..][0..8], .big);
            const right = std.mem.readInt(u64, b[index..][0..8], .big);
            if (left != right) return if (left < right) -1 else 1;
            if (index + 8 == common) break;
            index += 8;
        }
    } else while (index < common) : (index += 1) {
        if (a[index] != b[index]) return if (a[index] < b[index]) -1 else 1;
    }
    return if (a.len < b.len) -1 else if (a.len > b.len) 1 else 0;
}

test "orderLatin1 matches byte order at every length and mismatch position" {
    var a: [40]u8 = undefined;
    var b: [40]u8 = undefined;
    for (0..40) |i| a[i] = @intCast(0x20 + i * 5);
    for (0..41) |la| for (0..41) |lb| {
        b = a;
        const common = @min(la, lb);
        for (0..common + 1) |pos| {
            b = a;
            if (pos < common) b[pos] +%= if (pos % 2 == 0) 1 else 0xff;
            const expected: i32 = switch (std.mem.order(u8, a[0..la], b[0..lb])) {
                .lt => -1,
                .eq => 0,
                .gt => 1,
            };
            try std.testing.expectEqual(expected, orderLatin1(a[0..la], b[0..lb]));
        }
    };
}

pub fn compareStringValues(a: JSValue, b: JSValue) ?i32 {
    if (!a.isString() or !b.isString()) return null;
    if (a.same(b)) return 0;
    // Two flat Latin-1 bodies order by their bytes (code units below 0x100
    // compare as their byte values): no rope iterators.
    if (asFlat(a)) |a_flat| if (asFlat(b)) |b_flat| {
        if (!a_flat.isWide() and !b_flat.isWide()) return orderLatin1(a_flat.latin1(), b_flat.latin1());
    };

    const a_len = stringValueLen(a);
    const b_len = stringValueLen(b);

    var remaining = @min(a_len, b_len);
    var a_iter = StringValueIterator.init(a);
    var b_iter = StringValueIterator.init(b);
    var a_part = a_iter.next();
    var b_part = b_iter.next();
    var a_pos: usize = 0;
    var b_pos: usize = 0;

    while (remaining != 0) {
        const a_resolved = a_part orelse return null;
        const b_resolved = b_part orelse return null;
        const chunk_len = @min(remaining, @min(a_resolved.len() - a_pos, b_resolved.len() - b_pos));
        const cmp = compareResolved(
            resolvedSlice(a_resolved, a_pos, chunk_len),
            resolvedSlice(b_resolved, b_pos, chunk_len),
        );
        if (cmp != 0) return cmp;

        remaining -= chunk_len;
        a_pos += chunk_len;
        b_pos += chunk_len;
        if (a_pos == a_resolved.len()) {
            a_part = a_iter.next();
            a_pos = 0;
        }
        if (b_pos == b_resolved.len()) {
            b_part = b_iter.next();
            b_pos = 0;
        }
    }

    return if (a_len < b_len) -1 else if (a_len > b_len) 1 else 0;
}

/// Append `value`'s text to `buffer` as UTF-8. Non-string values append
/// nothing — callers coerce first when they need ToString.
///
/// This is the single owner of the operation qjs spells `JS_ToCStringLen2`.
/// Eight hand-written copies of it existed, and their
/// comments record the same defect being repaired independently six times:
/// latin1 0x80-0xFF must WIDEN to UTF-8 rather than land as raw bytes, and
/// UTF-16 surrogate pairs must combine into one 4-byte sequence rather than
/// encode per unit (the CESU-8 form, which cannot byte-match an astral needle
/// encoded the canonical way). It lives in core because two of the copies are
/// core files, which cannot import exec.
/// May grow the native output buffer, but never materializes a GC string or
/// invokes a GC/probe. Borrowed leaf views are consumed within this window.
pub fn appendValueUtf8(rt: *JSRuntime, buffer: *ByteList, value: JSValue) std.mem.Allocator.Error!void {
    if (!value.isString()) return;
    var borrow = @import("gc_scope.zig").NoGcScope{};
    borrow.activate(rt);
    defer borrow.deactivate();
    const allocator = rt.nativeAllocator();
    if (asFlat(value)) |flat| return appendResolvedUtf8(allocator, buffer, flat.resolveData());

    var iterator = StringValueIterator.init(value);
    var pending_high: ?u16 = null;
    while (iterator.next()) |chunk| {
        switch (chunk) {
            .latin1 => {
                // No Latin1 unit can complete a pending surrogate pair.
                if (pending_high) |high| try unicode.appendUtf8CodePoint(allocator, buffer, high);
                pending_high = null;
                try appendResolvedUtf8(allocator, buffer, chunk);
            },
            .utf16 => |units| {
                if (units.len == 0) continue;
                var start: usize = 0;
                if (pending_high) |high| {
                    if (unicode.isLowSurrogateUnit(units[0])) {
                        try unicode.appendUtf8CodePoint(allocator, buffer, unicode.codePointFromSurrogatePair(high, units[0]));
                        start = 1;
                    } else try unicode.appendUtf8CodePoint(allocator, buffer, high);
                    pending_high = null;
                }
                var end = units.len;
                if (end > start and unicode.isHighSurrogateUnit(units[end - 1])) {
                    end -= 1;
                    pending_high = units[end];
                }
                try unicode.appendUtf16UnitsAsUtf8(allocator, buffer, units[start..end]);
            },
        }
    }
    if (pending_high) |high| try unicode.appendUtf8CodePoint(allocator, buffer, high);
}

fn appendResolvedUtf8(allocator: std.mem.Allocator, buffer: *ByteList, data: String.ResolvedData) std.mem.Allocator.Error!void {
    switch (data) {
        .latin1 => |bytes| {
            if (isAsciiBytes(bytes)) return buffer.appendSlice(allocator, bytes);
            // A Latin-1 byte encodes to one or two UTF-8 bytes.
            try buffer.ensureUnusedCapacity(allocator, bytes.len * 2);
            for (bytes) |byte| {
                if (byte < 0x80) {
                    buffer.appendAssumeCapacity(byte);
                } else {
                    buffer.appendSliceAssumeCapacity(&.{ 0xc0 | (byte >> 6), 0x80 | (byte & 0x3f) });
                }
            }
        },
        .utf16 => |units| try unicode.appendUtf16UnitsAsUtf8(allocator, buffer, units),
    }
}

test "string boundary UTF8 streaming does not flatten ropes" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var roots = roots_mod.ExactValueRoots(3){};
    try roots.activate(rt);
    defer roots.deactivate();
    const left = try roots.ref(0);
    const right = try roots.ref(1);
    const input = try roots.ref(2);
    try left.set(rt, (try String.createUtf16(rt, &.{ 0xe9, 0xd83d })).value());
    try right.set(rt, (try String.createUtf16(rt, &.{ 0xde00, 'z', 0xd800 })).value());
    const rope = try String.createRope(rt, try left.get(rt), try right.get(rt));
    try input.set(rt, rope.value());
    var bytes = ByteList.empty;
    defer bytes.deinit(rt.nativeAllocator());
    try bytes.ensureTotalCapacity(rt.nativeAllocator(), 64);
    const before = rt.allocation_diagnostics.allocation_count;
    const epoch = rt.gc.collection_epoch;
    try appendValueUtf8(rt, &bytes, try input.get(rt));
    try std.testing.expectEqualStrings("\xc3\xa9\xf0\x9f\x98\x80z\xed\xa0\x80", bytes.items);
    try std.testing.expect(!rope.isLinearized());
    try std.testing.expectEqual(before, rt.allocation_diagnostics.allocation_count);
    try std.testing.expectEqual(epoch, rt.gc.collection_epoch);
    bytes.clearAndFree(rt.nativeAllocator());
    rt.setNativeBytesLimitForTest(rt.allocation_diagnostics.allocated_bytes);
    defer rt.setNativeBytesLimitForTest(null);
    try std.testing.expectError(error.OutOfMemory, appendValueUtf8(rt, &bytes, try input.get(rt)));
    try std.testing.expect(!rope.isLinearized());
    try std.testing.expectEqual(epoch, rt.gc.collection_epoch);
}

test "string boundary UTF8 streaming matches flat encoding across leaf forms" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var roots = roots_mod.ExactValueRoots(4){};
    try roots.activate(rt);
    defer roots.deactivate();
    const left = try roots.ref(0);
    const right = try roots.ref(1);
    const input = try roots.ref(2);
    const cached = try roots.ref(3);
    var expected = ByteList.empty;
    defer expected.deinit(rt.nativeAllocator());
    var actual = ByteList.empty;
    defer actual.deinit(rt.nativeAllocator());
    try actual.ensureTotalCapacity(rt.nativeAllocator(), 64);
    const units = [_]u16{ 'A', 0xe9, 0x100, 0xd800, 0xdbff, 0xdc00, 0xdfff };
    for (units) |first| {
        for (units) |second| {
            for (0..3) |kind| {
                try left.set(rt, (try String.createUtf16(rt, &.{ 'a', first })).value());
                try right.set(rt, (try String.createUtf16(rt, &.{ second, 0xd800 })).value());
                const rope = if (kind == 1)
                    try createTailBufferRope(rt, asFlat(try left.get(rt)).?, asFlat(try right.get(rt)).?)
                else
                    try String.createRope(rt, try left.get(rt), try right.get(rt));
                try input.set(rt, rope.value());
                if (kind == 2) try ensureFlat(rt, input.readOnly(), cached);
                expected.clearRetainingCapacity();
                try unicode.appendUtf16UnitsAsUtf8(rt.nativeAllocator(), &expected, &.{ 'a', first, second, 0xd800 });
                actual.clearRetainingCapacity();
                const allocations = rt.allocation_diagnostics.allocation_count;
                const epoch = rt.gc.collection_epoch;
                try appendValueUtf8(rt, &actual, try input.get(rt));
                try std.testing.expectEqualSlices(u8, expected.items, actual.items);
                try std.testing.expectEqual(kind == 2, rope.isLinearized());
                try std.testing.expectEqual(allocations, rt.allocation_diagnostics.allocation_count);
                try std.testing.expectEqual(epoch, rt.gc.collection_epoch);
            }
        }
    }
}

/// QJS `hash_string_rope`: hash leaf chunks in order without flattening. Flat
/// strings retain their existing cached hash; ropes intentionally do not add a
/// duplicate cache field, matching QJS's rope layout.
pub fn stringValueContentHash(value: JSValue) ?u32 {
    if (!value.isString()) return null;
    if (value.asStringBodyRaw()) |flat| return flat.contentHash();
    if (value.ropeBody()) |node| {
        if (node.flatString()) |flat| return flat.contentHash();
    }

    var iterator = StringValueIterator.init(value);
    var hash: u32 = 0;
    while (iterator.next()) |resolved| {
        hash = switch (resolved) {
            .latin1 => |bytes| hashLatin1(bytes, hash),
            .utf16 => |units| hashUtf16(units, hash),
        };
    }
    return foldHash30(hash);
}

fn resolvedSlice(resolved: String.ResolvedData, start: usize, len: usize) String.ResolvedData {
    return switch (resolved) {
        .latin1 => |bytes| .{ .latin1 = bytes[start..][0..len] },
        .utf16 => |units| .{ .utf16 = units[start..][0..len] },
    };
}

const StringValueInfo = struct {
    len: usize,
    depth: u8,
    wide: bool,
};

/// QJS `js_new_string_rope`'s one-tag-test operand classification.
fn stringValueInfo(value: JSValue) StringValueInfo {
    const tag = value.tagOf();
    const header = value.stringHeaderAssumeStringLike();
    if (tag == ValueTag.string_rope) {
        const node = StringRope.fromHeader(header);
        return .{ .len = node.len_(), .depth = node.depth, .wide = node.wide };
    }
    std.debug.assert(tag == ValueTag.string);
    const flat = String.fromHeader(header);
    return .{ .len = flat.len(), .depth = 0, .wide = flat.isWide() };
}

fn createRopeNode(
    rt: *JSRuntime,
    left: JSValue,
    right: JSValue,
    left_info: StringValueInfo,
    right_info: StringValueInfo,
) !*StringRope {
    var values = [_]JSValue{ left, right };
    const slots: []JSValue = &values;
    const slices = [_]runtime_owner.ValueRootSlice{.{ .mutable = &slots }};
    var roots = runtime_owner.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    const total = try std.math.add(usize, left_info.len, right_info.len);
    // Rope-concat length cap (qjs JS_ConcatString rope path, quickjs.c).
    if (total > max_length) return error.StringTooLong;
    const node = try allocRopeNode(rt);
    node.* = .{
        .left = values[0],
        .right = values[1],
        .len = @intCast(total),
        .depth = @max(left_info.depth, right_info.depth) +| 1,
        .wide = left_info.wide or right_info.wide,
        .rt = rt,
    };
    return node;
}

// Fibonacci buckets from QuickJS `rope_bucket_len`. The last
// entry is greater than `max_length`, so every valid string has a bucket.
const rope_bucket_len = [_]usize{
    1,         2,         3,         5,
    8,         13,        21,        34,
    55,        89,        144,       233,
    377,       610,       987,       1597,
    2584,      4181,      6765,      10946,
    17711,     28657,     46368,     75025,
    121393,    196418,    317811,    514229,
    832040,    1346269,   2178309,   3524578,
    5702887,   9227465,   14930352,  24157817,
    39088169,  63245986,  102334155, 165580141,
    267914296, 433494437, 701408733, 1134903170,
};

const RopeBuckets = [rope_bucket_len.len]JSValue;

/// Inserts one flat leaf into the Fibonacci buckets. The leaf ends up owned by
/// a bucket (or by a rope built from one); nothing is released on either path.
fn addRopeRebalanceLeaf(rt: *JSRuntime, buckets: *RopeBuckets, owned_leaf: JSValue) !void {
    const leaf_len = stringValueLen(owned_leaf);
    if (leaf_len == 0) {
        return;
    }

    var values = [_]JSValue{ owned_leaf, JSValue.undefinedValue() };
    const slots: []JSValue = &values;
    const slices = [_]runtime_owner.ValueRootSlice{.{ .mutable = &slots }};
    var roots = runtime_owner.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);

    var bucket_index: usize = 0;
    while (leaf_len >= rope_bucket_len[bucket_index + 1]) : (bucket_index += 1) {
        const bucket = buckets[bucket_index];
        if (!bucket.is(.undefined_value)) {
            buckets[bucket_index] = JSValue.undefinedValue();
            if (!values[1].is(.undefined_value)) {
                values[1] = (try String.createRope(rt, bucket, values[1])).value();
            } else {
                values[1] = bucket;
            }
        }
    }

    if (!values[1].is(.undefined_value)) {
        values[1] = (try String.createRope(rt, values[1], values[0])).value();
    } else {
        values[1] = values[0];
    }
    values[0] = JSValue.undefinedValue();

    while (!buckets[bucket_index].is(.undefined_value)) : (bucket_index += 1) {
        const bucket = buckets[bucket_index];
        buckets[bucket_index] = JSValue.undefinedValue();
        values[1] = (try String.createRope(rt, bucket, values[1])).value();
    }
    std.debug.assert(bucket_index < buckets.len);
    buckets[bucket_index] = values[1];
}

/// A run of adjacent short leaves, joined into one flat leaf before
/// bucketing. Without it, alternating prepend/append keeps adding one-unit
/// leaves on both edges and every rebalance walks all of them (quadratic
/// overall). The run is joined once, so it leaves no intermediate garbage.
const ShortLeafRun = struct {
    /// Rooted by `rebalanceRope`; entries past `count` stay undefined.
    leaves: [String.rope_short_len]JSValue = @splat(JSValue.undefinedValue()),
    count: usize = 0,
    len: usize = 0,

    fn add(run: *ShortLeafRun, rt: *JSRuntime, buckets: *RopeBuckets, leaf: JSValue) !void {
        const leaf_len = stringValueLen(leaf);
        if (leaf_len == 0) return;
        // A flush allocates; keep `leaf` rooted across it.
        var held = [_]JSValue{leaf};
        const slots: []JSValue = &held;
        const slices = [_]runtime_owner.ValueRootSlice{.{ .mutable = &slots }};
        var roots = runtime_owner.ValueRootFrame{ .slices = &slices };
        roots.activate(rt);
        defer roots.deactivate(rt);
        if (leaf_len >= String.rope_short_len) {
            try run.flush(rt, buckets);
            return addRopeRebalanceLeaf(rt, buckets, held[0]);
        }
        if (run.len + leaf_len > String.rope_short_len) try run.flush(rt, buckets);
        run.leaves[run.count] = held[0];
        run.count += 1;
        run.len += leaf_len;
    }

    fn flush(run: *ShortLeafRun, rt: *JSRuntime, buckets: *RopeBuckets) !void {
        if (run.count == 0) return;
        const joined = if (run.count == 1) run.leaves[0] else (String.createConcatParts(rt, run.leaves[0..run.count]) catch |err| switch (err) {
            error.ExpectedString => unreachable, // every entry is a rope leaf
            else => |e| return e,
        }).value();
        @memset(run.leaves[0..run.count], JSValue.undefinedValue());
        run.count = 0;
        run.len = 0;
        try addRopeRebalanceLeaf(rt, buckets, joined);
    }
};

fn collectRopeRebalanceLeaves(rt: *JSRuntime, buckets: *RopeBuckets, run: *ShortLeafRun, value: JSValue) !void {
    const node = value.ropeBody() orelse {
        return run.add(rt, buckets, value);
    };
    if (node.flatString()) |flat| {
        return run.add(rt, buckets, flat.value());
    }
    // A dependent view is an indivisible leaf: the buffer bytes past `len`
    // belong to a longer sibling view, so the rebalance must keep the node.
    if (node.buffer != null) {
        return run.add(rt, buckets, value);
    }

    // A collection during the left traversal may materialize the parent and
    // replace its child slots. Preserve both original children before recursing.
    var children = [_]JSValue{ node.left, node.right };
    const slots: []JSValue = &children;
    const slices = [_]runtime_owner.ValueRootSlice{.{ .mutable = &slots }};
    var roots = runtime_owner.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    try collectRopeRebalanceLeaves(rt, buckets, run, children[0]);
    try collectRopeRebalanceLeaves(rt, buckets, run, children[1]);
}

/// Returns a new balanced value without consuming `rope`. This is the Boehm,
/// Atkinson and Plass Fibonacci-bucket algorithm used by QuickJS
/// `js_rebalancee_string_rope`.
fn rebalanceRope(rt: *JSRuntime, rope: JSValue) !JSValue {
    var buckets: RopeBuckets = @splat(JSValue.undefinedValue());
    var run: ShortLeafRun = .{};
    var values = [_]JSValue{ rope, JSValue.undefinedValue() };
    const slots: []JSValue = &values;
    const bucket_slots: []JSValue = &buckets;
    const run_slots: []JSValue = &run.leaves;
    const slices = [_]runtime_owner.ValueRootSlice{ .{ .mutable = &slots }, .{ .mutable = &bucket_slots }, .{ .mutable = &run_slots } };
    var roots = runtime_owner.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);

    try collectRopeRebalanceLeaves(rt, &buckets, &run, values[0]);
    try run.flush(rt, &buckets);

    for (&buckets) |*entry| {
        const bucket = entry.*;
        if (bucket.is(.undefined_value)) continue;
        entry.* = JSValue.undefinedValue();
        if (!values[1].is(.undefined_value)) {
            values[1] = (try String.createRope(rt, bucket, values[1])).value();
        } else {
            values[1] = bucket;
        }
    }
    if (!values[1].is(.undefined_value)) return values[1];
    return (try String.createLatin1(rt, "")).value();
}

/// Total allocation size for a `StringRope` node: the padded metadata prefix
/// plus the node struct. The prefix is padded to the node's alignment so the
/// node lands aligned at `base + StringRope.metadata_prefix_size`.
const rope_node_alloc_size: usize = StringRope.metadata_prefix_size + @sizeOf(StringRope);

comptime {
    // The padded prefix must be a whole multiple of the node's alignment so the
    // struct that follows it stays aligned.
    std.debug.assert(StringRope.metadata_prefix_size % @alignOf(StringRope) == 0);
    std.debug.assert(StringRope.metadata_prefix_size == gc.string_prefix_size);
}

/// TGC S2-i: write `data` into `buf` starting at code-unit `offset`.
/// The destination width is the buffer's; a narrow source widens per unit,
/// and a wide source into a narrow buffer is impossible by construction (the
/// callers pick the buffer width from the OR of both operands).
fn writeTailUnits(buf: *StringBuffer, offset: u32, data: String.ResolvedData) void {
    if (std.debug.runtime_safety) {
        const meta = buf.header().metaConst();
        std.debug.assert(meta.flags.kind == .string_buffer);
        std.debug.assert(meta.alloc_info.heap_accounted);
        std.debug.assert(@as(usize, offset) + data.len() <= buf.capacity);
    }
    if (buf.is_wide) {
        const out = buf.utf16();
        switch (data) {
            .latin1 => |bytes| for (bytes, 0..) |byte, i| {
                out[offset + i] = byte;
            },
            .utf16 => |units| @memcpy(out[offset..][0..units.len], units),
        }
        return;
    }
    const out = buf.latin1();
    switch (data) {
        .latin1 => |bytes| @memcpy(out[offset..][0..bytes.len], bytes),
        .utf16 => unreachable,
    }
}

/// Seed capacity: 1.5x, not the growth path's 2x. The seed is the one
/// allocation an accumulator that never gets appended to again still pays,
/// and there are many of those (regexp's maxrss moved 139 MB -> 103 MB on
/// this constant alone). Amortization does not depend on it -- it is the
/// GROWTH factor that has to be geometric.
fn tailBufferSeedCapacityFor(total: usize) usize {
    const wanted = @max(total +| total / 2, String.tail_buffer_min_capacity);
    return @min(wanted, max_length);
}

/// Growth capacity: 2x, which is what makes a run of appends amortized O(1).
fn tailBufferCapacityFor(total: usize) usize {
    const doubled = total *| 2;
    const wanted = @max(doubled, String.tail_buffer_min_capacity);
    return @min(wanted, max_length);
}

/// TGC S2-i seed: `a ++ b` into a FRESH extensible tail buffer, returned as a
/// dependent view node. This still copies `a` once -- the amortization starts
/// with the next append, which writes only `b`'s units.
pub fn createTailBufferRope(rt: *JSRuntime, a: *String, b: *String) !*StringRope {
    var values = [_]JSValue{ a.value(), b.value() };
    const slots: []JSValue = &values;
    const slices = [_]runtime_owner.ValueRootSlice{.{ .mutable = &slots }};
    var roots = runtime_owner.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    const a_len = a.len();
    const total = try std.math.add(usize, a_len, b.len());
    if (total > max_length) return error.StringTooLong;
    const wide = a.isWide() or b.isWide();
    const buf = try createStringBuffer(rt, wide, tailBufferSeedCapacityFor(total));
    const headers = [_]runtime_owner.HeaderRootValue{.{ .header = buf.header() }};
    var buffer_root = runtime_owner.ValueRootFrame{ .headers = &headers };
    buffer_root.activate(rt);
    defer buffer_root.deactivate(rt);
    writeTailUnits(buf, 0, asFlat(values[0]).?.resolveData());
    writeTailUnits(buf, @intCast(a_len), asFlat(values[1]).?.resolveData());
    const node = try allocRopeNode(rt);
    node.* = .{
        .left = JSValue.undefinedValue(),
        .right = JSValue.undefinedValue(),
        .rt = rt,
        .buffer = buf,
        .len = @intCast(total),
        .depth = 1,
        .wide = wide,
        .extensible = true,
    };
    return node;
}

/// TGC S2-i append: `view ++ b` where `view` is a dependent view node.
///
/// The in-place arm is the amortized-O(1) one: `b`'s units go into the shared
/// buffer past `view.len`, which no live view names, and the append right
/// moves to the new node. Every other case (right already taken, buffer full,
/// buffer too narrow) allocates a doubled buffer and copies the prefix -- and
/// leaves `view` untouched, which is what makes `r1 = s + x; r2 = s + y`
/// correct without a refcount.
pub fn appendTailBufferRope(rt: *JSRuntime, view: *StringRope, b: *String) !*StringRope {
    var values = [_]JSValue{ view.value(), b.value() };
    const slots: []JSValue = &values;
    const slices = [_]runtime_owner.ValueRootSlice{.{ .mutable = &slots }};
    var roots = runtime_owner.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    const buf = view.buffer.?;
    const used = view.len;
    const total = try std.math.add(usize, @as(usize, used), b.len());
    if (total > max_length) return error.StringTooLong;
    const wide = buf.is_wide or b.isWide();

    if (view.extensible and wide == buf.is_wide and total <= buf.capacity) {
        // Allocate first: a collection here still sees `view` extensible over
        // an unmodified buffer, so the operation is all-or-nothing.
        const node = try allocRopeNode(rt);
        const current = values[0].ropeBody().?;
        // Reentrant materialization or append can change the representation
        // or spend the append right. Publish this node as an ordinary rope
        // instead of writing through the stale buffer borrow.
        if (current.buffer != buf or !current.extensible) {
            node.* = .{
                .left = values[0],
                .right = values[1],
                .rt = rt,
                .len = @intCast(total),
                .depth = current.depth +| 1,
                .wide = wide,
            };
            return node;
        }
        writeTailUnits(buf, used, asFlat(values[1]).?.resolveData());
        node.* = .{
            .left = JSValue.undefinedValue(),
            .right = JSValue.undefinedValue(),
            .rt = rt,
            .buffer = buf,
            .len = @intCast(total),
            .depth = 1,
            .wide = buf.is_wide,
            .extensible = true,
        };
        current.extensible = false;
        return node;
    }

    const next = try createStringBuffer(rt, wide, tailBufferCapacityFor(total));
    const headers = [_]runtime_owner.HeaderRootValue{.{ .header = next.header() }};
    var buffer_root = runtime_owner.ValueRootFrame{ .headers = &headers };
    buffer_root.activate(rt);
    defer buffer_root.deactivate(rt);
    // The source may now be flat. Read its current representation after GC.
    var offset: usize = 0;
    if (wide) copyRopeValueContent(u16, values[0], next.utf16(), &offset) else copyRopeValueContent(u8, values[0], next.latin1(), &offset);
    std.debug.assert(offset == used);
    writeTailUnits(next, used, asFlat(values[1]).?.resolveData());
    const node = try allocRopeNode(rt);
    node.* = .{
        .left = JSValue.undefinedValue(),
        .right = JSValue.undefinedValue(),
        .rt = rt,
        .buffer = next,
        .len = @intCast(total),
        .depth = 1,
        .wide = wide,
        .extensible = true,
    };
    return node;
}

/// Allocates a `StringRope` node with its leading collector metadata.
fn allocRopeNode(rt: *JSRuntime) !*StringRope {
    // Ropes never take the extent route: the node fits a block cell.
    comptime std.debug.assert(gc_block_heap.canAllocCellSize(rope_node_alloc_size));
    // TGC S2-f (3): same allocation-threshold boundary as flat bodies (see
    // `String.createUninitialized`). Before the cell pointer is taken.
    rt.collectBeforeObjectAllocation(rope_node_alloc_size);
    const base = (try rt.gc.createStringCell(gc.representation.rope_kind_tag, rope_node_alloc_size)).?;
    const node: *StringRope = @ptrCast(@alignCast(base + StringRope.metadata_prefix_size));
    rt.gc.addInitializedWithSizeNoFail(@ptrCast(node), gc_block_heap.accountedBodyBytesForRequest(rope_node_alloc_size, StringRope.metadata_prefix_size).?);
    return node;
}

/// QJS caps rope depth at 60 and walks its tree without allocating. Do the
/// same here: the only possible failure during flattening is allocation of the
/// destination flat string itself. Each unlinearized zjs rope contributes
/// `left ++ right`.
fn copyRopeContent(comptime T: type, root: *const StringRope, out: []T) void {
    std.debug.assert(root.isLinearized() or root.depth <= String.rope_max_depth);
    var offset: usize = 0;
    copyRopeNodeContent(T, root, out, &offset);
    std.debug.assert(offset == out.len);
}

fn copyRopeNodeContent(comptime T: type, node: *const StringRope, out: []T, offset: *usize) void {
    if (node.flatString()) |flat| {
        offset.* += copyResolvedUnits(T, out[offset.*..], flat.resolveData());
        return;
    }
    if (node.bufferView()) |view| {
        offset.* += copyResolvedUnits(T, out[offset.*..], view);
        return;
    }
    copyRopeValueContent(T, node.left, out, offset);
    copyRopeValueContent(T, node.right, out, offset);
}

fn copyRopeValueContent(comptime T: type, value: JSValue, out: []T, offset: *usize) void {
    if (value.ropeBody()) |node| {
        copyRopeNodeContent(T, node, out, offset);
        return;
    }
    if (value.asStringBodyRaw()) |flat| {
        offset.* += copyResolvedUnits(T, out[offset.*..], flat.resolveData());
    }
}

noinline fn copyResolvedUnits(comptime T: type, out: []T, resolved: String.ResolvedData) usize {
    return resolved.copyTo(out);
}

const InlineAllocationLayout = struct {
    total_size: usize,
};

/// TGC S4-a (D-S4-1): the rope discriminator is a GC kind, not a borrowed
/// `mark` bit. `allocRopeNode` stamps it in the prefix the allocator writes.
inline fn metaIsRope(meta: *const gc.Metadata) bool {
    return meta.flags.kind == .rope;
}

/// Registry-side size query for a string-family carrier (TGC S2). `header`
/// is the body pointer the JSValue payload names (String or StringRope);
/// the prefix sits eight bytes before it.
pub fn accountedAllocationSizeFromHeader(header: *const gc.Header) usize {
    const meta: *const gc.Metadata = @ptrFromInt(@intFromPtr(header) - gc.string_prefix_size);
    const total = if (metaIsRope(meta)) blk: {
        break :blk rope_node_alloc_size;
    } else blk: {
        const body: *const String = @ptrCast(@alignCast(header));
        const layout = if (body.len_meta.is_wide)
            inlineAllocationLayout(.utf16, body.len_meta.len).?
        else
            inlineAllocationLayout(.latin1, body.len_meta.len).?;
        break :blk layout.total_size;
    };
    if (gc.Registry.isBlockCellHeader(header)) {
        return gc_block_heap.accountedBodyBytesForRequest(total, gc.string_prefix_size).?;
    }
    return total - gc.string_prefix_size;
}

/// Sweep-time death of a condemned string-family BLOCK CELL (TGC S2 §5.7
/// "sweep dispatch"). `header` is the body pointer (cell base + 8, the same
/// convention `traceRopeEdges` uses); the prefix at `header - 8` tells a
/// rope from a flat body. Nothing here touches a refcount and nothing calls
/// `JSValue.free`: a rope's `left`/`right` are traced values the sweep
/// reclaims on their own, and only an atom-table entry needs an explicit
/// hand-off before a flat symbol body's cell goes back.
pub fn destroyCellFromHeader(rt: *JSRuntime, header: *gc.Header) void {
    std.debug.assert(gc.Registry.isBlockCellHeader(header));
    const meta: *const gc.Metadata = @ptrFromInt(@intFromPtr(header) - gc.string_prefix_size);
    if (meta.flags.kind == .symbol) {
        @import("symbol.zig").Symbol.destroy(rt, header);
        return;
    }
    if (meta.flags.kind == .string_buffer) {
        destroyStringBufferCell(rt, header);
        return;
    }
    // Inline BigInts share the block heap but are not prefix carriers; only
    // the teardown walk below brings one here.
    if (meta.flags.kind == .big_int) {
        @import("bigint.zig").BigInt.destroyFromHeader(rt, header);
        return;
    }
    // TGC S4-b/S4-c: teardown walks this funnel over every PREFIX CARRIER,
    // which now includes the property/array storage cells and the a-class
    // payload cells. They are pure memory. A missing arm here does not merely
    // leak -- the flat-body arm below would read a payload's bytes as a
    // `String` -- so the set must stay exactly `kindIsPrefixCarrier` minus the
    // string family.
    if (meta.flags.kind == .property_storage or
        meta.flags.kind == .array_storage or
        meta.flags.kind == .payload)
    {
        rt.gc.destroyStorageCell(header);
        return;
    }
    if (metaIsRope(meta)) {
        const node: *StringRope = @ptrCast(@alignCast(header));
        rt.gc.unpublishStringCell(header, gc_block_heap.accountedBodyBytesForRequest(rope_node_alloc_size, StringRope.metadata_prefix_size).?);
        rt.gc.destroyStringCell(node, rope_node_alloc_size);
        return;
    }
    const body: *String = @ptrCast(@alignCast(header));
    // Bodies carry a dynamic atom id: the table must stop naming the body
    // before its memory is recycled. TGC S3-c made the two kinds differ --
    // a string atom's `str` is a droppable cache (the handshake just unbinds
    // it), a value symbol's body IS the entry's identity (the handshake
    // retires or weakens the entry).
    const atom_id = body.atom_id;
    if (atom_id != String.no_atom_id and !atom_id.isConst() and !atom_id.isTaggedInt()) {
        rt.atoms.onStringBodyDead(atom_id, body);
    }
    const layout = if (body.len_meta.is_wide)
        inlineAllocationLayout(.utf16, body.len_meta.len).?
    else
        inlineAllocationLayout(.latin1, body.len_meta.len).?;
    rt.gc.unpublishStringCell(header, gc_block_heap.accountedBodyBytesForRequest(layout.total_size, gc.string_prefix_size).?);
    rt.gc.destroyStringCell(body, layout.total_size);
}

/// Runtime teardown twin of the sweep: every remaining string cell (and
/// block-cell BigInt) and extent is dead by definition. Cells are collected first so freeing does
/// not disturb the bitmap walk.
pub fn destroyAllStringCarriersForDeinit(rt: *JSRuntime) void {
    var cells = std.ArrayList(*gc.Header).empty;
    defer cells.deinit(std.heap.page_allocator);
    // One reservation for the whole live string population is the common
    // path; the walk below then appends into reserved memory and never
    // allocates. Teardown must not abort on a failed reservation, so the
    // fallback is a slower shape of the same work rather than a `@panic`:
    // destroy what was recorded plus the one cell that did not fit, then
    // restart the walk over a strictly smaller population. Progress is at
    // least one cell per pass, so this terminates with zero spare memory.
    cells.ensureTotalCapacity(std.heap.page_allocator, rt.gc.liveCountKind(.string) +
        rt.gc.liveCountKind(.rope) + rt.gc.liveCountKind(.string_buffer) +
        rt.gc.liveCountKind(.property_storage) + rt.gc.liveCountKind(.array_storage) +
        rt.gc.liveCountKind(.payload) + rt.gc.liveCountKind(.symbol) +
        rt.gc.liveCountKind(.big_int)) catch {};
    while (true) {
        cells.clearRetainingCapacity();
        var overflow: ?*gc.Header = null;
        var it = rt.gc.objectIterator(.all);
        while (it.next()) |header| {
            const kind = header.metaConst().flags.kind;
            if (!gc.kindIsPrefixCarrier(kind) and kind != .big_int) continue;
            if (!gc.Registry.isBlockCellHeader(header)) continue;
            cells.append(std.heap.page_allocator, header) catch {
                // The iterator is abandoned here, so destroying out of the
                // walk cannot disturb it.
                overflow = header;
                break;
            };
        }
        for (cells.items) |header| destroyCellFromHeader(rt, header);
        const pending = overflow orelse break;
        destroyCellFromHeader(rt, pending);
    }
    const heap = &rt.gc.block_heap;
    // Major epochs are even; the next one matches no recorded extent mark.
    _ = heap.sweepExtents(heap.mark_epoch +% 2, @ptrCast(rt), destroyDeadStringExtent);
}

/// TGC S2 extent sweep (spec §5.7): destroy every string extent the major did
/// not mark. The collector calls this after the bitmap sweep (the block cells'
/// twin is `destroyCellFromHeader`); returns the count destroyed.
pub fn sweepExtents(rt: *JSRuntime) usize {
    const heap = &rt.gc.block_heap;
    return heap.sweepExtents(heap.mark_epoch, @ptrCast(rt), destroyDeadStringExtent);
}

/// Minor twin of `sweepExtents` (spec 7.2 (2)): destroy every extent in
/// the heap's young list the minor did not mark. Sound for the same reason
/// the young cell sweep is: an old object's write to a young extent is in the
/// remembered set (`generationalBarrierValue`; `cycleMarkHeader` accepts the
/// string tags), the minor force-traces every remembered owner, and an extent
/// has no out-edges of its own -- ropes always fit a cell.
pub fn sweepYoungExtents(rt: *JSRuntime) usize {
    const heap = &rt.gc.block_heap;
    return heap.sweepYoungExtents(heap.mark_epoch, @ptrCast(rt), destroyDeadStringExtent);
}

/// `Heap.sweepExtents` callback: the same handshake a condemned flat
/// cell performs, then the registry unpublish and the memory return.
/// `base` is the allocation start (prefix), `user_bytes` the request.
fn destroyDeadStringExtent(ctx: *anyopaque, base: usize, user_bytes: usize, needs_finalizer: bool) void {
    const rt: *JSRuntime = @ptrCast(@alignCast(ctx));
    const meta: *const gc.Metadata = @ptrFromInt(base);
    if (meta.flags.kind == .symbol) {
        @import("symbol.zig").Symbol.destroy(rt, @ptrFromInt(base + gc.string_prefix_size));
        return;
    }
    // TGC S4-d spec 2.4: the table row already answered "does this death owe
    // anything?". Only a string body bound to a DYNAMIC atom ever sets it, so
    // an unstamped extent skips the kind dispatch and the atom probe outright.
    if (!needs_finalizer) {
        const plain: *gc.Header = @ptrFromInt(base + gc.string_prefix_size);
        rt.gc.unpublishStringExtent(plain, user_bytes - gc.string_prefix_size);
        rt.gc.destroyStringExtent(plain, user_bytes);
        return;
    }
    // TGC S4 spec 2.2 "destroy_by_kind": the extent tables hold every prefix
    // carrier over the cell ceiling, so the callback dispatches. Ropes always
    // fit a cell (`allocRopeNode` asserts it at comptime), so the two live
    // answers are a flat body (atom handshake) and a tail buffer (pure
    // memory).
    std.debug.assert(meta.alloc_info.standalone);
    if (meta.flags.kind == .string_buffer or
        meta.flags.kind == .property_storage or
        meta.flags.kind == .array_storage or
        meta.flags.kind == .payload)
    {
        // TGC S2-i tail buffer, the TGC S4-b storage cells and the TGC S4-c
        // payload cells share one answer: unpublish, then hand the mapping
        // back. None owns an atom entry, an edge or an external resource, and
        // `user_bytes` from the extent table is the only size record a bare
        // carrier has. (An a-class payload STRUCT always fits a block cell;
        // the extent route is reachable through the subordinate slices --
        // a bound-argument array or reaction list past the small-class ceiling.)
        const body: *gc.Header = @ptrFromInt(base + gc.string_prefix_size);
        rt.gc.unpublishStringExtent(body, user_bytes - gc.string_prefix_size);
        rt.gc.destroyStringExtent(body, user_bytes);
        return;
    }
    std.debug.assert(meta.flags.kind == .string);
    const header: *gc.Header = @ptrFromInt(base + gc.string_prefix_size);
    const body: *String = @ptrCast(@alignCast(header));
    std.debug.assert(accountedAllocationSizeFromHeader(header) == user_bytes - gc.string_prefix_size);
    // Symbol-body handshake: a dynamic atom whose body just died must drop
    // or weaken its entry (spec §5.7 atom ownership rule). Const and
    // tagged-int ids have no entry to tell.
    const atom_id = body.atom_id;
    if (atom_id != String.no_atom_id and !atom_id.isConst() and !atom_id.isTaggedInt()) {
        rt.atoms.onStringBodyDead(atom_id, body);
    }
    rt.gc.unpublishStringExtent(header, user_bytes - gc.string_prefix_size);
    rt.gc.destroyStringExtent(body, user_bytes);
}

/// Child edges of a rope node: `left`/`right`. Flat bodies are leaves and
/// never reach here -- `traceHeaderEdges` dispatches on the `.rope` kind
/// (TGC S4-a) instead of re-reading the prefix discriminator.
pub fn traceRopeEdges(rt: *JSRuntime, visitor: anytype, header: *gc.Header) !void {
    _ = rt;
    std.debug.assert(metaIsRope(@ptrFromInt(@intFromPtr(header) - gc.string_prefix_size)));
    const node: *StringRope = @ptrCast(@alignCast(header));
    // TGC S2-i: the tail buffer is a storage cell with no edges of its own;
    // every view that can still read it reports it here. A view's
    // `left`/`right` are undefined VALUES (not garbage pointers), so the two
    // visits below stay unconditional and branch-free.
    if (node.buffer) |buf| {
        std.debug.assert(buf.header().metaConst().flags.kind == .string_buffer);
        try gc_visit.storageCell(visitor, .{ .slot = @ptrCast(&node.buffer) });
    }
    try gc_visit.value(visitor, &node.left);
    try gc_visit.value(visitor, &node.right);
}

fn inlineAllocationLayout(comptime tag: String.StorageTag, unit_count: usize) ?InlineAllocationLayout {
    const unit_size = switch (tag) {
        .latin1 => @sizeOf(u8),
        .utf16 => @sizeOf(u16),
    };
    // The allocation base carries the Metadata prefix, so it is 8-aligned;
    // that covers `String` (4) and the u16 FAM.
    const payload_units = switch (tag) {
        // latin1 keeps a trailing NUL terminator (qjs `str8` is NUL-terminated).
        .latin1 => finalLatin1AllocationLen(unit_count) orelse return null,
        .utf16 => unit_count,
    };
    const payload_size = std.math.mul(usize, unit_size, payload_units) catch return null;
    // Layout: [Metadata prefix (8B)] [String struct] [char FAM]. `payload_offset`
    // is measured from the struct base to the FAM; the allocation additionally
    // carries the leading prefix, so the total starts with it.
    const struct_and_payload = std.math.add(usize, payload_offset, payload_size) catch return null;
    const total_size = std.math.add(usize, gc.string_prefix_size, struct_and_payload) catch return null;
    return .{
        .total_size = total_size,
    };
}

fn finalLatin1AllocationLen(unit_count: usize) ?usize {
    return std.math.add(usize, unit_count, 1) catch null;
}

fn writeLatin1Terminator(bytes: []u8) void {
    bytes.ptr[bytes.len] = 0;
}

/// Folds a full 32-bit content hash into the 30-bit `HashMeta.hash` field,
/// bumping a computed 0 to 1 (qjs `js_string_compute_hash`). Callers that hash
/// string content WITHOUT a `String` object (e.g. the Map latin1-concat fast
/// path) must fold too, so their bucket matches `contentHash()`.
pub fn foldHash30(full: u32) u30 {
    const raw: u30 = @truncate(full);
    return if (raw == 0) 1 else raw;
}

pub fn hashLatin1(bytes: []const u8, seed: u32) u32 {
    var h = seed;
    for (bytes) |byte| h = h *% 263 +% byte;
    return h;
}

fn hashUtf16(units: []const u16, seed: u32) u32 {
    var h = seed;
    for (units) |unit| h = h *% 263 +% unit;
    return h;
}

fn eqlUtf16Latin1(units: []const u16, bytes: []const u8) bool {
    if (units.len != bytes.len) return false;
    for (units, bytes) |unit, byte| {
        if (unit != byte) return false;
    }
    return true;
}

const Utf8Plan = struct {
    units: usize,
    wide: bool,
};

/// Validate a WTF-8 description without allocating a temporary String.
pub fn validateUtf8Length(bytes: []const u8) !void {
    const plan = try scanUtf8(bytes);
    if (plan.units > max_length) return error.StringTooLong;
}

fn scanUtf8(bytes: []const u8) StringError!Utf8Plan {
    var i: usize = 0;
    var units: usize = 0;
    var wide = false;
    while (i < bytes.len) {
        // Mostly-ASCII text: count the run without decoding it.
        const run = asciiRunLen(bytes[i..]);
        i += run;
        units += run;
        if (i == bytes.len) break;
        const decoded = try decodeOne(bytes, i);
        i = decoded.next;
        if (decoded.codepoint <= 0xff) {
            units += 1;
        } else if (decoded.codepoint <= 0xffff) {
            wide = true;
            units += 1;
        } else {
            wide = true;
            units += 2;
        }
    }
    return .{ .units = units, .wide = wide };
}

fn decodeUtf8(bytes: []const u8, latin1: ?[]u8, utf16: ?[]u16) StringError!usize {
    var in_i: usize = 0;
    var out_i: usize = 0;
    while (in_i < bytes.len) {
        // An ASCII run is its own Latin-1 / UTF-16 encoding.
        const run = asciiRunLen(bytes[in_i..]);
        if (run != 0) {
            const ascii = bytes[in_i..][0..run];
            if (latin1) |out| {
                @memcpy(out[out_i..][0..run], ascii);
            } else if (utf16) |out| {
                for (ascii, out[out_i..][0..run]) |byte, *unit| unit.* = byte;
            }
            in_i += run;
            out_i += run;
            if (in_i == bytes.len) break;
        }
        const decoded = try decodeOne(bytes, in_i);
        in_i = decoded.next;

        if (latin1) |out| {
            if (decoded.codepoint > 0xff) return error.InvalidUtf8;
            out[out_i] = @intCast(decoded.codepoint);
            out_i += 1;
        } else if (utf16) |out| {
            if (decoded.codepoint <= 0xffff) {
                out[out_i] = @intCast(decoded.codepoint);
                out_i += 1;
            } else {
                const pair = unicode.surrogatePairFromCodePoint(decoded.codepoint);
                out[out_i] = pair.high;
                out[out_i + 1] = pair.low;
                out_i += 2;
            }
        }
    }
    return out_i;
}

const Decoded = struct {
    codepoint: u21,
    next: usize,
};

fn decodeOne(bytes: []const u8, index: usize) StringError!Decoded {
    const b0 = bytes[index];
    if (b0 < 0x80) return .{ .codepoint = b0, .next = index + 1 };

    if (b0 & 0xe0 == 0xc0) {
        if (index + 1 >= bytes.len) return error.InvalidUtf8;
        const b1 = bytes[index + 1];
        if (b1 & 0xc0 != 0x80) return error.InvalidUtf8;
        const cp: u21 = (@as(u21, b0 & 0x1f) << 6) | (b1 & 0x3f);
        if (cp < 0x80) return error.InvalidUtf8;
        return .{ .codepoint = cp, .next = index + 2 };
    }

    if (b0 & 0xf0 == 0xe0) {
        if (index + 2 >= bytes.len) return error.InvalidUtf8;
        const b1 = bytes[index + 1];
        const b2 = bytes[index + 2];
        if (b1 & 0xc0 != 0x80 or b2 & 0xc0 != 0x80) return error.InvalidUtf8;
        const cp: u21 = (@as(u21, b0 & 0x0f) << 12) | (@as(u21, b1 & 0x3f) << 6) | (b2 & 0x3f);
        // The lexer uses WTF-8/CESU-8-style three-byte sequences as an
        // internal transport for lone surrogate escapes (`"\uD800"`).
        // JavaScript strings are UTF-16 code-unit sequences, so preserve
        // that code unit here instead of rejecting it as external UTF-8.
        if (cp < 0x800) return error.InvalidUtf8;
        return .{ .codepoint = cp, .next = index + 3 };
    }

    if (b0 & 0xf8 == 0xf0) {
        if (index + 3 >= bytes.len) return error.InvalidUtf8;
        const b1 = bytes[index + 1];
        const b2 = bytes[index + 2];
        const b3 = bytes[index + 3];
        if (b1 & 0xc0 != 0x80 or b2 & 0xc0 != 0x80 or b3 & 0xc0 != 0x80) return error.InvalidUtf8;
        const cp: u21 = (@as(u21, b0 & 0x07) << 18) | (@as(u21, b1 & 0x3f) << 12) | (@as(u21, b2 & 0x3f) << 6) | (b3 & 0x3f);
        if (cp < 0x10000 or cp > 0x10ffff) return error.InvalidUtf8;
        return .{ .codepoint = cp, .next = index + 4 };
    }

    return error.InvalidUtf8;
}

test "string ascii byte helper covers byte boundary" {
    try std.testing.expect(isAsciiBytes(""));
    try std.testing.expect(isAsciiBytes("plain/ascii-127\x7f"));
    try std.testing.expect(!isAsciiBytes("latin1-\xc3\xa9"));
    try std.testing.expect(!isAsciiBytes(&.{0x80}));
}

test "string compare uses code-unit ordering for same and mixed width strings" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const latin_a = try String.createUtf8(rt, "abc");
    const latin_b = try String.createUtf8(rt, "abd");
    try std.testing.expectEqual(@as(i32, 0), latin_a.compare(latin_a));
    try std.testing.expect(latin_a.compare(latin_b) < 0);

    const latin1 = try String.createUtf8(rt, "é");
    const utf16_same = try String.createUtf16(rt, &.{0x00e9});
    try std.testing.expect(latin1.eqlString(utf16_same));

    const wide_a = try String.createUtf16(rt, &.{0x0100});
    const wide_b = try String.createUtf16(rt, &.{ 0x00ff, 0x0100 });
    try std.testing.expect(wide_a.compare(wide_b) > 0);

    const wide_parent = try String.createUtf16(rt, &.{ 0x0100, 'a' });
    const wide_slice = try String.createSlice(rt, wide_parent, 1, 1);
    const latin_single = try String.createUtf8(rt, "a");
    try std.testing.expectEqual(@as(i32, 0), latin_single.compare(wide_slice));
}

test "flatStringsEqNear matches js_string_eq on same-width flats" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const a = try String.createUtf8(rt, "k0");
    const b = try String.createUtf8(rt, "k0");
    const c = try String.createUtf8(rt, "k32");
    const empty_a = try String.createUtf8(rt, "");
    const empty_b = try String.createUtf8(rt, "");
    const wide_a = try String.createUtf16(rt, &[_]u16{ 0x3b1, 0x3b2 });
    const wide_b = try String.createUtf16(rt, &[_]u16{ 0x3b1, 0x3b2 });
    const wide_c = try String.createUtf16(rt, &[_]u16{ 0x3b1, 0x3b3 });

    try std.testing.expectEqual(true, flatStringsEqNear(a, a).?);
    try std.testing.expectEqual(true, flatStringsEqNear(a, b).?);
    try std.testing.expectEqual(false, flatStringsEqNear(a, c).?);
    try std.testing.expectEqual(true, flatStringsEqNear(empty_a, empty_b).?);
    try std.testing.expectEqual(true, flatStringsEqNear(wide_a, wide_b).?);
    try std.testing.expectEqual(false, flatStringsEqNear(wide_a, wide_c).?);
    try std.testing.expect(flatStringsEq(a, b));
    try std.testing.expect(!flatStringsEq(a, c));
}

test "string compare short-circuits equal interned atom ids" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const first = try String.createUtf8(rt, "length");
    const first_atom = try first.internAtom(rt);

    const second = try String.createUtf8(rt, "length");
    const second_atom = try second.internAtom(rt);

    try std.testing.expectEqual(first_atom, second_atom);
    try std.testing.expect(first != second);
    try std.testing.expectEqual(@as(i32, 0), first.compare(second));
}

const std = @import("std");
const ByteList = @import("byte_list.zig").ByteList;
fn dropGcPtr(ptr: anytype) void {
    @memset(std.mem.asBytes(ptr), 0);
}

fn tailBufferText(rt: *JSRuntime, allocator: std.mem.Allocator, value: JSValue) ![]u8 {
    _ = rt;
    var out = ByteList.empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    const len = stringValueLen(value);
    while (index < len) : (index += 1) {
        const unit = stringValueCodeUnitAt(value, index).?;
        try out.append(allocator, @intCast(unit & 0xff));
    }
    return out.toOwnedSlice(allocator);
}

test "strings choose QuickJS-style 8-bit or 16-bit storage" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ascii = try String.createUtf8(rt, "abc");
    try std.testing.expect(!ascii.isWide());
    try std.testing.expectEqual(@as(usize, 3), ascii.len());
    try std.testing.expect(ascii.eqlBytes("abc"));
    // `hash == 0` is the qjs "not yet computed" sentinel.
    try std.testing.expectEqual(@as(u32, 0), ascii.hash_meta.hash);
    const computed = ascii.contentHash();
    try std.testing.expect(computed != 0);
    // Stable across repeated demands.
    try std.testing.expectEqual(computed, ascii.contentHash());
    try std.testing.expect(ascii.hash_meta.hash != 0);

    const latin1 = try String.createUtf8(rt, "é");
    try std.testing.expect(!latin1.isWide());
    try std.testing.expectEqual(@as(usize, 1), latin1.len());
    try std.testing.expectEqual(@as(u16, 0x00e9), latin1.codeUnitAt(0));

    const wide = try String.createUtf8(rt, "Ā");
    try std.testing.expect(wide.isWide());
    try std.testing.expectEqual(@as(usize, 1), wide.len());
    try std.testing.expectEqual(@as(u16, 0x0100), wide.codeUnitAt(0));

    const face = try String.createUtf8(rt, "😀");
    try std.testing.expect(face.isWide());
    try std.testing.expectEqual(@as(usize, 2), face.len());
    try std.testing.expectEqual(@as(u16, 0xd83d), face.codeUnitAt(0));
    try std.testing.expectEqual(@as(u16, 0xde00), face.codeUnitAt(1));

    const lone_surrogate = try String.createUtf8(rt, "\xED\xA0\x80");
    try std.testing.expect(lone_surrogate.isWide());
    try std.testing.expectEqual(@as(usize, 1), lone_surrogate.len());
    try std.testing.expectEqual(@as(u16, 0xd800), lone_surrogate.codeUnitAt(0));
}

test "ASCII suffix concatenation preserves source width with one result allocation" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const narrow_source = try String.createLatin1(rt, "ab");
    const narrow_allocations = rt.allocation_diagnostics.allocation_count;
    const narrow = try String.createValueAsciiSuffix(rt, narrow_source.value(), "y");
    try std.testing.expect(!narrow.isWide());
    try std.testing.expect(narrow.eqlBytes("aby"));
    try std.testing.expectEqual(narrow_allocations + 1, rt.allocation_diagnostics.allocation_count);

    const wide_source = try String.createUtf16(rt, &.{ 0x0100, 'a' });
    const wide_allocations = rt.allocation_diagnostics.allocation_count;
    const wide = try String.createValueAsciiSuffix(rt, wide_source.value(), "y");
    try std.testing.expect(wide.isWide());
    try std.testing.expectEqual(@as(usize, 3), wide.len());
    try std.testing.expectEqual(@as(u16, 0x0100), wide.codeUnitAt(0));
    try std.testing.expectEqual(@as(u16, 'a'), wide.codeUnitAt(1));
    try std.testing.expectEqual(@as(u16, 'y'), wide.codeUnitAt(2));
    try std.testing.expectEqual(wide_allocations + 1, rt.allocation_diagnostics.allocation_count);
}

test "flat strings store characters inline in a single fixed-size allocation" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    // QuickJS `JSString` keeps characters inline (a flexible array member),
    // so creating a flat string is exactly one allocation and holds no spare
    // capacity to append into.
    const fixed_allocations = rt.allocation_diagnostics.allocation_count;
    var fixed = try String.createLatin1(rt, "abc");
    try std.testing.expectEqual(@as(usize, 3), fixed.len());
    try std.testing.expect(!fixed.isWide());
    try std.testing.expect(fixed.eqlBytes("abc"));
    try std.testing.expectEqual(fixed_allocations + 1, rt.allocation_diagnostics.allocation_count);
    dropGcPtr(&fixed);
    _ = try rt.collectForTest();
    try std.testing.expectEqual(fixed_allocations, rt.allocation_diagnostics.allocation_count);
}

test "string materialization flat rope wide and tail views support aliases and cached reads" {
    for (0..5) |kind| {
        const rt = try JSRuntime.create(std.testing.allocator, .{});
        defer rt.destroy();
        var roots = roots_mod.ExactValueRoots(4){};
        try roots.activate(rt);
        defer roots.deactivate();
        const left = try roots.ref(0);
        const right = try roots.ref(1);
        const input = try roots.ref(2);
        const output = try roots.ref(3);
        try left.set(rt, if (kind == 2 or kind == 4)
            (try String.createUtf16(rt, &.{ 0x100, 'x' })).value()
        else
            (try String.createAscii(rt, "left")).value());
        try right.set(rt, (try String.createAscii(rt, "right")).value());
        const value = switch (kind) {
            0 => try left.get(rt),
            3, 4 => (try createTailBufferRope(rt, asFlat(try left.get(rt)).?, asFlat(try right.get(rt)).?)).value(),
            else => (try String.createRope(rt, try left.get(rt), try right.get(rt))).value(),
        };
        try input.set(rt, value);
        try output.set(rt, JSValue.int32(99));
        try std.testing.expectEqual(kind == 0, asFlat(value) != null);
        try ensureFlat(rt, input.readOnly(), output);
        try std.testing.expectEqual(value.bits, (try input.get(rt)).bits);
        const flat = asFlat(try output.get(rt)).?;
        if (kind == 2 or kind == 4) {
            try std.testing.expect(flat.isWide());
            try std.testing.expectEqual(@as(u16, 0x100), flat.codeUnitAt(0));
            try std.testing.expectEqual(@as(usize, 7), flat.len());
        } else try std.testing.expect(flat.eqlBytes(if (kind == 0) "left" else "leftright"));
        const allocations = rt.allocation_diagnostics.allocation_count;
        // Cached ropes still do not satisfy a pure flat-value projection.
        try std.testing.expectEqual(kind == 0, asFlat(try input.get(rt)) != null);
        try ensureFlat(rt, input.readOnly(), input);
        try std.testing.expectEqual(flat, asFlat(try input.get(rt)).?);
        try ensureFlat(rt, input.readOnly(), input);
        try std.testing.expectEqual(allocations, rt.allocation_diagnostics.allocation_count);
    }
}

test "string materialization OOM preserves input output and alias" {
    for (0..3) |kind| {
        const rt = try JSRuntime.create(std.testing.allocator, .{});
        defer rt.destroy();
        rt.forcePreciseRootScanForTest();
        defer rt.restoreDefaultRootScanForTest();
        var roots = roots_mod.ExactValueRoots(4){};
        try roots.activate(rt);
        defer roots.deactivate();
        const left = try roots.ref(0);
        const right = try roots.ref(1);
        const input = try roots.ref(2);
        const output = try roots.ref(3);
        try left.set(rt, if (kind == 1)
            (try String.createUtf16(rt, &.{ 0x100, 0x200 })).value()
        else
            (try String.createAscii(rt, "left")).value());
        try right.set(rt, (try String.createAscii(rt, "right")).value());
        const rope = if (kind == 2)
            try createTailBufferRope(rt, asFlat(try left.get(rt)).?, asFlat(try right.get(rt)).?)
        else
            try String.createRope(rt, try left.get(rt), try right.get(rt));
        try input.set(rt, rope.value());
        try output.set(rt, (try String.createAscii(rt, "unchanged")).value());
        const source_bits = (try input.get(rt)).bits;
        const output_bits = (try output.get(rt)).bits;
        rt.setMemoryLimit(0);
        defer rt.setMemoryLimit(null);
        try std.testing.expectError(error.OutOfMemory, ensureFlat(rt, input.readOnly(), output));
        try std.testing.expectError(error.OutOfMemory, ensureFlat(rt, input.readOnly(), input));
        try std.testing.expectEqual(source_bits, (try input.get(rt)).bits);
        try std.testing.expectEqual(output_bits, (try output.get(rt)).bits);
        try std.testing.expect(!rope.isLinearized());
        try std.testing.expect(asFlat(try output.get(rt)).?.eqlBytes("unchanged"));
        rt.setMemoryLimit(null);
        try ensureFlat(rt, input.readOnly(), output);
        try std.testing.expect(rope.isLinearized());
    }
}

test "string materialization keeps graph alive across allocation probe collection" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var roots = roots_mod.ExactValueRoots(3){};
    try roots.activate(rt);
    defer roots.deactivate();
    const input = try roots.ref(0);
    const right = try roots.ref(1);
    const output = try roots.ref(2);
    try input.set(rt, (try String.createAscii(rt, "collected-")).value());
    try right.set(rt, (try String.createAscii(rt, "rope")).value());
    try input.set(rt, (try String.createRope(rt, try input.get(rt), try right.get(rt))).value());
    try right.set(rt, JSValue.undefinedValue());
    const Probe = struct {
        rt: *JSRuntime,
        calls: usize = 0,
        failure: ?gc.CollectionError = null,
        fn collect(raw: ?*anyopaque, _: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            _ = self.rt.collectForTest() catch |err| {
                self.failure = err;
            };
        }
    };
    var probe = Probe{ .rt = rt };
    const saved_fn = rt.gc.heap_budget.installProbe(.{ .run = Probe.collect, .context = &probe });
    defer rt.gc.heap_budget.restoreProbe(saved_fn);
    try ensureFlat(rt, input.readOnly(), output);
    if (probe.failure) |err| return err;
    try std.testing.expect(probe.calls > 0);
    try std.testing.expect(asFlat(try output.get(rt)).?.eqlBytes("collected-rope"));
}

test "string materialization rejects invalid input and output before mutation" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const other = try JSRuntime.create(std.testing.allocator, .{});
    defer other.destroy();
    var roots = roots_mod.ExactValueRoots(2){};
    try roots.activate(rt);
    defer roots.deactivate();
    var foreign = roots_mod.ExactValueRoots(1){};
    try foreign.activate(other);
    defer foreign.deactivate();
    const input = try roots.ref(0);
    const output = try roots.ref(1);
    try output.set(rt, JSValue.int32(23));
    try std.testing.expectError(error.ExpectedString, ensureFlat(rt, input.readOnly(), output));
    try input.set(rt, (try String.createAscii(rt, "flat")).value());
    try std.testing.expectError(error.WrongRuntime, ensureFlat(rt, input.readOnly(), try foreign.ref(0)));
    const expired = try foreign.ref(0);
    foreign.deactivate();
    try std.testing.expectError(error.WrongRuntime, ensureFlat(rt, input.readOnly(), expired));
    var local = roots_mod.ExactValueRoots(1){};
    try local.activate(rt);
    const expired_local = try local.ref(0);
    local.deactivate();
    try std.testing.expectError(error.InactiveRoot, ensureFlat(rt, input.readOnly(), expired_local));
    try std.testing.expectEqual(@as(?i32, 23), (try output.get(rt)).as(.int));
}

test "string materialization reentrant flatten refreshes tail backing" {
    try testReentrantTailCopy(.flatten);
}

test "string boundary concat allocation rederives tail backing after reentry" {
    try testReentrantTailCopy(.concat);
}

test "string boundary slice allocation rederives tail backing after reentry" {
    try testReentrantTailCopy(.slice);
}

test "string boundary ASCII suffix rederives a reused tail buffer" {
    try testReentrantTailCopy(.suffix);
}

test "string boundary ASCII case mapping rederives a reused tail buffer" {
    try testReentrantTailCopy(.lower);
    try testReentrantTailCopy(.upper);
}

test "string boundary tail append rechecks reentrant materialization" {
    try testReentrantTailCopy(.append);
    try testReentrantTailCopy(.append_wide);
}

fn testReentrantTailCopy(mode: enum { flatten, concat, slice, suffix, lower, upper, append, append_wide }) !void {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var roots = roots_mod.ExactValueRoots(4){};
    try roots.activate(rt);
    defer roots.deactivate();
    const input = try roots.ref(0);
    const right = try roots.ref(1);
    const nested_output = try roots.ref(2);
    const output = try roots.ref(3);
    try input.set(rt, (try String.createAscii(rt, "reentrant-")).value());
    try right.set(rt, (try String.createAscii(rt, "tail")).value());
    try input.set(rt, (try createTailBufferRope(rt, asFlat(try input.get(rt)).?, asFlat(try right.get(rt)).?)).value());
    const old_buffer = (try input.get(rt)).ropeBody().?.buffer.?;
    if (mode == .append or mode == .append_wide) try right.set(rt, (try String.createUtf16(rt, if (mode == .append) &.{'y'} else &.{0x100})).value());
    const Probe = struct {
        rt: *JSRuntime,
        input: roots_mod.RootedValueRef,
        output: roots_mod.MutableRootedValueRef,
        old_buffer_address: usize,
        buffer_capacity: usize,
        reused: bool = false,
        calls: usize = 0,
        once: bool,
        failure: ?anyerror = null,
        fn run(raw: ?*anyopaque, _: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.once and self.calls != 0) return;
            self.calls += 1;
            ensureFlat(self.rt, self.input, self.output) catch |err| {
                self.failure = err;
                return;
            };
            // Linearization dropped the old buffer edge. Reclaim it before
            // the outer materialization resumes its copy.
            _ = self.rt.collectForTest() catch |err| {
                self.failure = err;
                return;
            };
            // Reuse reclaimed storage through the real allocator. Poisoning
            // a live replacement buffer makes a stale borrow observable
            // without dereferencing freed memory in the test itself.
            for (0..8192) |_| {
                const buffer = createStringBuffer(self.rt, false, self.buffer_capacity) catch |err| {
                    self.failure = err;
                    return;
                };
                @memset(buffer.latin1(), 'Z');
                if (@intFromPtr(buffer) == self.old_buffer_address) {
                    self.reused = true;
                    break;
                }
            }
        }
    };
    var probe = Probe{
        .rt = rt,
        .input = input.readOnly(),
        .output = nested_output,
        .old_buffer_address = @intFromPtr(old_buffer),
        .buffer_capacity = old_buffer.capacity,
        .once = mode == .append or mode == .append_wide,
    };
    const saved_fn = rt.gc.heap_budget.installProbe(.{ .run = Probe.run, .context = &probe });
    defer rt.gc.heap_budget.restoreProbe(saved_fn);
    switch (mode) {
        .concat => {
            var parts = [_]JSValue{ try input.get(rt), try input.get(rt), JSValue.int32(123) };
            try output.set(rt, (try String.createConcatParts(rt, &parts)).value());
        },
        .slice => try output.set(rt, (try String.createValueSlice(rt, try input.get(rt), 9, 5)).value()),
        .suffix => try output.set(rt, (try String.createValueAsciiSuffix(rt, try input.get(rt), "y")).value()),
        .lower => try output.set(rt, (try String.createValueAsciiCaseMapped(rt, try input.get(rt), .lower)).?.value()),
        .upper => try output.set(rt, (try String.createValueAsciiCaseMapped(rt, try input.get(rt), .upper)).?.value()),
        .flatten => try ensureFlat(rt, input.readOnly(), output),
        .append, .append_wide => try output.set(rt, (try appendTailBufferRope(rt, (try input.get(rt)).ropeBody().?, asFlat(try right.get(rt)).?)).value()),
    }
    if (probe.failure) |err| return err;
    try std.testing.expect(probe.calls > 0);
    try std.testing.expect(probe.reused);
    if (mode != .append and mode != .append_wide) try std.testing.expect(asFlat(try output.get(rt)) != null);
    var bytes = ByteList.empty;
    defer bytes.deinit(rt.nativeAllocator());
    try appendValueUtf8(rt, &bytes, try output.get(rt));
    try std.testing.expectEqualStrings(switch (mode) {
        .concat => "reentrant-tailreentrant-tail123",
        .slice => "-tail",
        .suffix => "reentrant-taily",
        .flatten, .lower => "reentrant-tail",
        .upper => "REENTRANT-TAIL",
        .append => "reentrant-taily",
        .append_wide => "reentrant-tail\xc4\x80",
    }, bytes.items);
}

test "rope nodes keep the compact tree-only layout" {
    // QJS's node is just u32/u8/u8 plus two JSValues. zjs additionally needs
    // one runtime pointer for its context-free borrowed-string API and, since
    // TGC S2-i, one tail-buffer pointer (the dependent-view slot that carries
    // amortized `s = s + x` without a refcount). Ropes must not regress
    // beyond that into cached-flat/hash or destroy-link state.
    const compact_limit = 2 * @sizeOf(JSValue) + 2 * @sizeOf(*anyopaque) + 8;
    try std.testing.expect(@sizeOf(StringRope) <= compact_limit);
    // The tail slot is the ONLY growth S2-i is allowed: the flags it needs
    // ride in the padding the node already had.
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(StringRope));
}

test "S2-i tail buffer views read, compare and hash exactly like the flat string" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const left = try String.createLatin1(rt, "abcdefgh");
    const right = try String.createLatin1(rt, "IJ");
    const view = try createTailBufferRope(rt, left, right);
    try std.testing.expect(view.buffer != null);
    try std.testing.expect(view.isExtensibleView());
    try std.testing.expect(!view.isLinearized());

    const flat = try String.createLatin1(rt, "abcdefghIJ");
    try std.testing.expectEqual(@as(usize, 10), stringValueLen(view.value()));
    try std.testing.expectEqual(@as(?i32, 0), compareStringValues(view.value(), flat.value()));
    try std.testing.expectEqual(
        stringValueContentHash(flat.value()).?,
        stringValueContentHash(view.value()).?,
    );
    const text = try tailBufferText(rt, std.testing.allocator, view.value());
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("abcdefghIJ", text);

    // A view materializes by copying its prefix out; the flat body it caches
    // is a `String` of its own and the buffer edge is dropped.
    const materialized = try view.flatten();
    try std.testing.expect(materialized.eqlBytes("abcdefghIJ"));
    try std.testing.expect(view.buffer == null);
    try std.testing.expect(!view.isExtensibleView());
    try std.testing.expect(view.isLinearized());
    // A second read is idempotent and does not re-allocate.
    try std.testing.expectEqual(materialized, try view.flatten());
}

test "S2-i in-place append moves the extensible right and leaves the shorter view intact" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const seed_left = try String.createLatin1(rt, "0123456789");
    const seed_right = try String.createLatin1(rt, "ab");
    const s = try createTailBufferRope(rt, seed_left, seed_right);
    const shared = s.buffer.?;

    const x = try String.createLatin1(rt, "XX");
    const r1 = try appendTailBufferRope(rt, s, x);
    // In place: same buffer, right transferred.
    try std.testing.expectEqual(shared, r1.buffer.?);
    try std.testing.expect(r1.isExtensibleView());
    try std.testing.expect(!s.isExtensibleView());
    try std.testing.expectEqual(@as(usize, 12), s.len_());

    // Second fork off `s`: the right is spent, so this must COPY rather than
    // overwrite the bytes `r1` still names. This is the case `rc == 1` used
    // to answer.
    const y = try String.createLatin1(rt, "YY");
    const r2 = try appendTailBufferRope(rt, s, y);
    try std.testing.expect(r2.buffer.? != shared);

    const s_text = try tailBufferText(rt, std.testing.allocator, s.value());
    defer std.testing.allocator.free(s_text);
    const r1_text = try tailBufferText(rt, std.testing.allocator, r1.value());
    defer std.testing.allocator.free(r1_text);
    const r2_text = try tailBufferText(rt, std.testing.allocator, r2.value());
    defer std.testing.allocator.free(r2_text);
    try std.testing.expectEqualStrings("0123456789ab", s_text);
    try std.testing.expectEqualStrings("0123456789abXX", r1_text);
    try std.testing.expectEqualStrings("0123456789abYY", r2_text);
}

test "S2-i tail buffer doubles on overflow and widens on a utf16 append" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const seed_left = try String.createLatin1(rt, "ab");
    const seed_right = try String.createLatin1(rt, "cd");
    var view = try createTailBufferRope(rt, seed_left, seed_right);
    const first_capacity = view.buffer.?.capacity;
    try std.testing.expect(first_capacity >= 4);

    const chunk = try String.createLatin1(rt, "0123456789");
    var appended: usize = 0;
    while (view.buffer.?.capacity == first_capacity) : (appended += 1) {
        view = try appendTailBufferRope(rt, view, chunk);
        if (appended > 64) return error.TestUnexpectedResult;
    }
    // Growth is geometric, not one-unit-at-a-time.
    try std.testing.expect(view.buffer.?.capacity >= 2 * view.len_());
    try std.testing.expectEqual(@as(usize, 4 + appended * 10), view.len_());
    try std.testing.expect(!view.buffer.?.is_wide);

    const wide = try String.createUtf16(rt, &.{0x4e2d});
    const widened = try appendTailBufferRope(rt, view, wide);
    try std.testing.expect(widened.buffer.?.is_wide);
    try std.testing.expect(widened.wide);
    try std.testing.expectEqual(view.len_() + 1, widened.len_());
    try std.testing.expectEqual(
        @as(?u16, 0x4e2d),
        stringValueCodeUnitAt(widened.value(), widened.len_() - 1),
    );
    // The narrow predecessor still reads its own prefix.
    const narrow_text = try tailBufferText(rt, std.testing.allocator, view.value());
    defer std.testing.allocator.free(narrow_text);
    try std.testing.expectEqual(view.len_(), narrow_text.len);
}

test "rope index compare and hash traverse nested leaves without flattening" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const left = try String.createLatin1(rt, "ab");
    const right = try String.createUtf16(rt, &.{ 0x0100, 'c' });
    const inner = try String.createRope(rt, left.value(), right.value());
    const inner_value = inner.value();
    const suffix = try String.createLatin1(rt, "!");
    const outer = try String.createRope(rt, inner_value, suffix.value());
    const outer_value = outer.value();

    const expected = try String.createUtf16(rt, &.{ 'a', 'b', 0x0100, 'c', '!' });

    try std.testing.expectEqual(@as(?u16, 'a'), stringValueCodeUnitAt(outer_value, 0));
    try std.testing.expectEqual(@as(?u16, 0x0100), stringValueCodeUnitAt(outer_value, 2));
    try std.testing.expectEqual(@as(?u16, '!'), stringValueCodeUnitAt(outer_value, 4));
    try std.testing.expectEqual(@as(?u16, null), stringValueCodeUnitAt(outer_value, 5));

    try std.testing.expectEqual(@as(?i32, 0), compareStringValues(outer_value, expected.value()));
    try std.testing.expect(stringValuesEqual(outer_value, expected.value()));
    try std.testing.expectEqual(expected.contentHash(), stringValueContentHash(outer_value).?);
    try std.testing.expectEqual(expected.contentHash(), outer.contentHash());

    // These QJS-style readers must leave both levels as ropes.
    try std.testing.expect(!inner.isLinearized());
    try std.testing.expect(!outer.isLinearized());
}

test "nested ropes preserve immutable child content" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const left = try String.createLatin1(rt, "abc");
    const right = try String.createLatin1(rt, "def");
    const inner = try String.createRope(rt, left.value(), right.value());
    _ = inner.value();
    const suffix = try String.createLatin1(rt, "XY");
    const outer = try String.createRope(rt, inner.value(), suffix.value());
    _ = outer.value();

    const outer_flat = try outer.flatten();
    try std.testing.expect(outer_flat.eqlBytes("abcdefXY"));
    const inner_flat = try inner.flatten();
    try std.testing.expect(inner_flat.eqlBytes("abcdef"));
}

test "indexOfLatin1 and countLatin1 agree with the standard library on every needle and start" {
    const haystacks = [_][]const u8{
        "",
        "a",
        "the quick brown fox jumps over the lazy dog the",
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab",
        "abababababababababababababababababababababab",
        &@as([70]u8, @splat('x')) ++ "needle of more than sixteen bytes" ++ &@as([5]u8, @splat('y')),
    };
    const needles = [_][]const u8{ "", "a", "b", "the", "ab", "aab", "ba", " ", "dog the", "zz", "needle of more than sixteen bytes", "aaaaaaaaaaaaaaaab" };
    for (haystacks) |haystack| {
        for (needles) |needle| {
            for (0..haystack.len + 2) |from| {
                const expected: ?usize = if (from > haystack.len) null else std.mem.indexOfPos(u8, haystack, from, needle);
                try std.testing.expectEqual(expected, String.indexOfLatin1(haystack, needle, from));
            }
            if (needle.len != 0) try std.testing.expectEqual(std.mem.count(u8, haystack, needle), String.countLatin1(haystack, needle));
        }
    }
}
